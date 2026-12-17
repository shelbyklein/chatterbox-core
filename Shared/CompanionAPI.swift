import Foundation

/// The first four views share a segmented control. Desk keeps its own badge and animation.
enum MacToolbarView: String, CaseIterable, Identifiable {
    case activity, hubs, chats, agents, desk
    static let preferenceKey = "macToolbarViewIcons"
    static let segments: [Self] = [.activity, .hubs, .chats, .agents]

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var defaultIcon: String {
        switch self {
        case .activity: "waveform.path"
        case .hubs: "atom"
        case .chats: "bubble.left"
        case .agents: "person.2"
        case .desk: "lamp.desk"
        }
    }
}

/// What Chatterbox on the Mac and the Chatterbox iPhone app say to each other. The Mac
/// serves this over HTTP on the home network and Tailscale; every call but pairing carries
/// the token the phone got when it paired.
enum Companion {
    static let port: UInt16 = Flavor.current.companionPort
    /// Bonjour service type, for finding the Mac on the same Wi-Fi.
    static let serviceType = Flavor.current.bonjourType
    static let tokenHeader = "X-Chatterbox-Token"
    /// The newest items a chat sends at once; older ones are left out.
    static let itemLimit = 300

    struct PushRegistration: Codable, Equatable, Sendable {
        var token: String
        /// sandbox for development installs, production for TestFlight/App Store.
        var environment: String
        var enabled: Bool
        var valid: Bool {
            ["sandbox", "production"].contains(environment) && token.range(of: "^[0-9a-fA-F]{64,512}$", options: .regularExpression) != nil
        }
    }

    struct PairRequest: Codable {
        var code: String
        var deviceName: String
    }

    /// Where the Mac can be reached right now (its addresses change, and Tailscale may have
    /// been off when the phone paired).
    struct Addresses: Codable {
        var addresses: [String]
    }

    struct PairResponse: Codable {
        var token: String
        var macName: String
        /// Where else the Mac can be reached, such as its Tailscale address.
        var addresses: [String]
    }

    /// Only provider colors travel between devices. Each provider has a separate
    /// revision so a delayed reply cannot undo another model's more recent edit.
    struct ModelColors: Codable, Equatable, Sendable {
        struct Choice: Codable, Equatable, Sendable {
            let value: String
            let changed: Int64
        }

        static let builtIn = ["claude":"#D97757", "codex":"#10A37F", "gemini":"#4C8DF6", "bedrock":"#FF9900"]
        static let keys = ["claude":"readerClaudeColor", "codex":"readerCodexColor",
                           "gemini":"readerGeminiColor", "bedrock":"readerBedrockColor"]
        static let presets: Set<String> = ["accent","blue","purple","pink","orange","teal","gray"]
        static func valid(_ value: String) -> Bool {
            presets.contains(value) || (value.utf8.count == 7 && value.first == "#" &&
                value.utf8.dropFirst().allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        }
        static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
        private(set) var choices: [String: Choice] = [:]

        var isValid: Bool {
            choices.allSatisfy { Self.keys[$0.key] != nil && Self.valid($0.value.value) &&
                $0.value.changed > 0 && $0.value.changed <= Self.now + 300_000 }
        }
        func value(_ provider: String) -> String {
            choices[provider]?.value ?? Self.builtIn[provider] ?? "accent"
        }

        /// Untouched defaults have no vote. Preserve each pre-sync customization,
        /// preferring the desktop when two legacy choices disagree.
        static func initial(_ defaults: UserDefaults, desktop: Bool) -> Self {
            var palette = Self()
            for (provider, key) in keys {
                guard let value = defaults.string(forKey: key), valid(value), value != builtIn[provider] else { continue }
                palette.choices[provider] = Choice(value: value, changed: desktop ? 2 : 1)
            }
            return palette
        }
        mutating func edit(_ changes: [String:String], at time: Int64 = Self.now) {
            for (provider, value) in changes where Self.keys[provider] != nil && Self.valid(value) {
                let last = choices[provider]?.changed ?? 0
                choices[provider] = Choice(value: value, changed: max(time, last + 1))
            }
        }
        func merging(_ other: Self) -> Self {
            guard other.isValid else { return self }
            var result = self
            result.choices.merge(other.choices) { a,b in
                (a.changed, a.value) < (b.changed, b.value) ? b : a
            }
            return result
        }
        func display(in defaults: UserDefaults) {
            for (provider, choice) in choices {
                guard let key = Self.keys[provider], defaults.string(forKey: key) != choice.value else { continue }
                defaults.set(choice.value, forKey: key)
            }
        }
    }

    /// The chat list, grouped the way the Mac's sidebar is.
    struct ChatList: Codable {
        var revision: Int
        var groups: [ChatGroup]
        /// Active threads not represented in a sidebar group (for example,
        /// an empty named chat). Only the combined directory displays these.
        var directoryExtras: [ChatSummary]? = nil
        /// Pins that show everywhere.
        var pins: [Pin]? = nil
        /// Actual turn-end events, newest first. Missing on older Macs.
        var activity: [TurnCompletion]? = nil
        /// How hard the Mac is working (the Activity header's dot). Missing on older Macs.
        var pressure: Pressure? = nil
        /// When each chat was last viewed on Mac or phone, so unread marks stay in sync.
        var seenAt: [String: Date]? = nil
        /// Mac toolbar overrides keyed by view identity, independent of mobile tab order.
        /// Older Macs omit this field. An empty dictionary restores the built-in symbols.
        var viewIcons: [String: String]? = nil
        /// Absent on earlier Macs. An empty palette still supports synchronization.
        var modelColors: ModelColors? = nil
    }

    /// GET /v1/pressure (socket: operation "pressure"; event "pressure.changed"): how hard the
    /// Mac is working, as the background service sees it every 10 s, and what Chatterbox holds
    /// back because of it (ChatterboxDaemon/PressureMonitor.swift). The service that acts for
    /// the Mac also writes it to ~/Library/Caches/Chatterbox/pressure.json for build-lock.sh.
    struct Pressure: Codable, Equatable, Hashable {
        /// "ok", "busy" or "overloaded".
        var level: String
        /// Since when it's been at this level.
        var since: Date?
        var updatedAt: Date
        /// `updatedAt` in seconds since 1970, for shell scripts.
        var updated: Int
        /// One line: why it's at this level (or, at OK, the readings).
        var summary: String
        var reasons: [String] = []
        /// "normal", "warning" or "critical".
        var memory: String
        var swapUsedGB: Double
        /// How much swap grew in the last 5 minutes.
        var swapGrowthGB: Double
        var compressedGB: Double? = nil
        var load1: Double
        var load5: Double
        var load15: Double
        var cores: Int
        /// "nominal", "fair", "serious" or "critical".
        var thermal: String
        /// What Chatterbox is holding back right now, one line each.
        var holding: [String] = []
        /// Work threads waiting for the Mac (new ones not started, or next turns held).
        var waiting: Int = 0
        /// How much of the CPU was in use since the service's last look, percent; nil from a Mac
        /// that doesn't send it. Overloaded once this or `memoryPercent` stays over 95%.
        var cpuPercent: Int? = nil
        /// How much of the Mac's memory is used, percent (as Activity Monitor counts it); nil from
        /// a Mac that doesn't send it.
        var memoryPercent: Int? = nil

        init(level: String, since: Date? = nil, updatedAt: Date, updated: Int, summary: String, reasons: [String] = [], memory: String,
             swapUsedGB: Double, swapGrowthGB: Double, compressedGB: Double? = nil, load1: Double, load5: Double, load15: Double, cores: Int,
             thermal: String, holding: [String] = [], waiting: Int = 0, cpuPercent: Int? = nil, memoryPercent: Int? = nil) {
            self.level = level; self.since = since; self.updatedAt = updatedAt; self.updated = updated; self.summary = summary
            self.reasons = reasons; self.memory = memory; self.swapUsedGB = swapUsedGB; self.swapGrowthGB = swapGrowthGB
            self.compressedGB = compressedGB; self.load1 = load1; self.load5 = load5; self.load15 = load15; self.cores = cores
            self.thermal = thermal; self.holding = holding; self.waiting = waiting; self.cpuPercent = cpuPercent
            self.memoryPercent = memoryPercent
        }

        /// Leniently: it rides on the chat list, which must never fail over a field here that a
        /// newer or older Mac leaves out.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            level = try c.decode(String.self, forKey: .level)
            since = try? c.decodeIfPresent(Date.self, forKey: .since)
            updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()
            updated = (try? c.decodeIfPresent(Int.self, forKey: .updated)) ?? Int(updatedAt.timeIntervalSince1970)
            summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
            reasons = (try? c.decodeIfPresent([String].self, forKey: .reasons)) ?? []
            memory = (try? c.decodeIfPresent(String.self, forKey: .memory)) ?? "normal"
            swapUsedGB = (try? c.decodeIfPresent(Double.self, forKey: .swapUsedGB)) ?? 0
            swapGrowthGB = (try? c.decodeIfPresent(Double.self, forKey: .swapGrowthGB)) ?? 0
            compressedGB = try? c.decodeIfPresent(Double.self, forKey: .compressedGB)
            load1 = (try? c.decodeIfPresent(Double.self, forKey: .load1)) ?? 0
            load5 = (try? c.decodeIfPresent(Double.self, forKey: .load5)) ?? 0
            load15 = (try? c.decodeIfPresent(Double.self, forKey: .load15)) ?? 0
            cores = (try? c.decodeIfPresent(Int.self, forKey: .cores)) ?? 0
            thermal = (try? c.decodeIfPresent(String.self, forKey: .thermal)) ?? "nominal"
            holding = (try? c.decodeIfPresent([String].self, forKey: .holding)) ?? []
            waiting = (try? c.decodeIfPresent(Int.self, forKey: .waiting)) ?? 0
            cpuPercent = try? c.decodeIfPresent(Int.self, forKey: .cpuPercent)
            memoryPercent = try? c.decodeIfPresent(Int.self, forKey: .memoryPercent)
        }

        /// "Mac OK", "Mac busy", "Mac overloaded".
        var label: String { level == "overloaded" ? "Mac overloaded" : level == "busy" ? "Mac busy" : "Mac OK" }
        var isOK: Bool { level != "busy" && level != "overloaded" }
        /// The always-on reading beside the dot: "CPU 23% · Memory 61%" (what decides the level);
        /// from an older Mac without them, "Load 10/16", plus memory when it isn't normal.
        var reading: String {
            if let cpuPercent, let memoryPercent { return "CPU \(cpuPercent)% \u{00B7} Memory \(memoryPercent)%" }
            guard cores > 0 else { return label }
            let load = "Load \(Int(load1.rounded()))/\(cores)"
            return memory == "normal" || memory.isEmpty ? load : "\(load) · memory \(memory)"
        }
    }

    struct TurnCompletion: Codable, Identifiable, Hashable {
        var id: UUID
        var chatID: UUID
        var title: String
        var backend: String
        var endedAt: Date
    }

    /// Something pinned on the Mac: a website (opens on the phone), or an app, file, or
    /// Shortcut (opens on the Mac).
    struct Pin: Codable, Hashable, Identifiable {
        var id: UUID
        var title: String
        /// "website", "app", "file", or "shortcut".
        var kind: String
        var target: String
    }

    struct InstructionsRequest: Codable {
        var text: String
    }

    struct PromotionRequest: Codable {
        enum Kind: String, Codable, Identifiable { case studio, project; var id: String { rawValue } }
        var kind: Kind
        var studioID: UUID? = nil
        var name: String? = nil
        var folder: String? = nil
        var newFolderName: String? = nil
        var keepFolder: Bool = true
    }

    struct PromotionOptions: Codable {
        struct Destination: Codable, Identifiable {
            var id: UUID
            var name: String
            var folder: String
        }
        var currentFolder: String
        var studios: [Destination]
    }

    struct ProjectFolders: Codable {
        struct Folder: Codable, Identifiable {
            var path: String
            var name: String
            var id: String { path }
        }
        var path: String
        var parent: String?
        var folders: [Folder]
    }

    /// A slash command or Codex skill the chat can use.
    struct Command: Codable, Hashable, Identifiable {
        var id: String { name }
        var name: String
        var detail: String
        var argumentHint: String?
    }

    struct ChatGroup: Codable, Identifiable {
        enum Kind: String, Codable {
            case projects, studio, chats, agents

            init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                if raw == "assistants" { self = .agents; return }
                guard let kind = Self(rawValue: raw) else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown ChatGroup.Kind: \(raw)"))
                }
                self = kind
            }
        }
        var id: String
        var kind: Kind
        var title: String
        var chats: [ChatSummary]
        /// A Studio's id, instructions, and pins.
        var studioID: UUID? = nil
        /// A Hub's id when this group carries a Hub's native threads (`kind` stays `.studio`
        /// on the wire so older iOS builds decode without error).
        var hubID: UUID? = nil
        var instructions: String? = nil
        var pins: [Pin]? = nil
    }

    struct ChatSummary: Codable, Identifiable, Hashable {
        var id: UUID
        var title: String
        /// A project's name, shown above the chat's title.
        var project: String?
        /// What happened last, or the chat's title.
        var subtitle: String?
        var backend: String
        var isRunning: Bool
        var isWaitingOnYou: Bool
        var updatedAt: Date
        /// A project's own pins.
        var pins: [Pin]? = nil
        /// A worktree of the project listed just before it: its branch, shown nested under it.
        var worktreeBranch: String? = nil
        /// The parent project chat's ID when this session is a git worktree. Older Macs omit it.
        var worktreeOf: UUID? = nil
        /// A temporary independent conversation, listed under this parent when available.
        var sidechatOf: UUID? = nil
        /// A sidequest: the chat it reports back to, its task, and whether it has. Older Macs omit them.
        var sidequestOf: UUID? = nil
        var sidequestTask: String? = nil
        var sidequestReturned: Bool? = nil
        /// A project's tags, and how active the chat is: turns in the last day and week, and
        /// its average turns a day since it started (for chats from before turns were timed).
        var tags: [String]? = nil
        var turnsToday: Int? = nil
        var turnsThisWeek: Int? = nil
        var turnsPerDay: Double? = nil
        /// Latest image preview, fetched separately as a bounded thumbnail.
        var thumbnail: File? = nil
        /// Opaque cache revision for the project's logo/icon (/v1/chats/<id>/project-icon); nil when none.
        var projectIcon: String? = nil
        /// Stable identity for the reply in progress; absent on older Macs.
        var turnStartedAt: Date? = nil
        /// A regular chat that can become a Project or join a Studio. Older Macs omit it.
        var canPromote: Bool? = nil
        /// The session's Brief, which both agents get (older Macs send none).
        var brief: String? = nil
        /// Pinned on the Mac (Pin to Top): its place among the pins, first is 0.
        var pinnedRank: Int? = nil
        /// A work thread (plans/work-threads.md): the front thread it reports to. Older Macs omit it.
        var workOf: UUID? = nil
        /// Amazon Bedrock model ID when this session runs on Bedrock. Older Macs omit it.
        var bedrockModel: String? = nil
        /// Queued user prompts waiting at the bottom of this session; nil/0 when none.
        var queuedCount: Int? = nil
        /// Set when this session belongs to a Desk Agent;
        /// shown in the dedicated Agents view rather than cluttering the main session list.
        var agentID: UUID? = nil
        /// Newest final reply's display images/GIFs for active chats, so the mobile app can
        /// prefetch them into its shared cache before the user even taps into the chat.
        var latestMedia: [File]? = nil
        /// Active subagents currently running inside this session, shown as nested pills on cards.
        /// Nil when none are running (or from older Macs).
        var activeSubagents: [BackgroundTask]? = nil
        /// Hub membership & Space context (Phase 3); older Macs and older iOS builds ignore safely.
        var hubID: UUID? = nil
        var hubName: String? = nil
        var spaceName: String? = nil
        var threadFolder: String? = nil
        /// Current open Desk status when this session is linked to an open Desk card
        /// ("needsYou", "working", "ready", "waiting", "todo"). Nil when not linked,
        /// completed, or from an older Mac.
        var deskStatus: String? = nil

        /// Effective provider identity for colors and icons ("bedrock" when on Bedrock).
        var displayBackend: String { bedrockModel != nil ? "bedrock" : backend }
        /// True for the permanent top-level Chatterbox project thread (cannot be archived or deleted).
        var isMainChatterboxThread: Bool {
            guard worktreeBranch == nil, worktreeOf == nil, sidechatOf == nil, sidequestOf == nil, workOf == nil, agentID == nil else {
                return false
            }
            return project?.caseInsensitiveCompare("Chatterbox") == .orderedSame
        }
    }

    /// One chat, with its recent transcript.
    struct ChatDetail: Codable {
        var revision: Int
        var summary: ChatSummary
        /// e.g. "Claude · Opus 5.5 · Medium effort"
        var settings: String
        var items: [Item]
        /// Items before these that were left out.
        var earlierCount: Int
        /// What can be changed: agent, model, effort, mode, presets.
        var options: ChatOptions? = nil
        var isArchived: Bool? = nil
        /// A project's chat: there's one per folder, so it isn't forked.
        var canFork: Bool? = nil
        /// When the reply in progress started, for its running time.
        var turnStartedAt: Date? = nil
        var backgroundTasks: [BackgroundTask]? = nil
        /// How full the agent's context is, 0–1, once known.
        var contextFraction: Double? = nil
        var contextTokens: Int? = nil
        /// Gemini-only: cumulative inline media bytes in the current `agy` session (limit 24 MiB).
        var geminiMediaBytes: Int? = nil
        var geminiMediaExceeded: Bool? = nil
        /// Where `!` commands run.
        var folder: String? = nil
        var commands: [Command]? = nil
        /// Next Steps (a Chatterbox plugin): up to three prompts you might send next.
        var nextSteps: [String]? = nil
        /// A front thread's work threads (its Work strip), newest first; done ones for a week.
        /// Nil with none, or from an older Mac.
        var work: [WorkThread]? = nil
        /// In a work thread: its front thread's title, for the "Work for" header.
        var workOfTitle: String? = nil
        // About this thread (the Mac's thread sidebar, the phone's About panel). Older Macs omit them.
        /// The folder's git branch, in a repository.
        var branch: String? = nil
        /// The machine it runs on, when that isn't the Mac ("Shelby-PC").
        var machine: String? = nil
        /// The Studio it's in.
        var studio: String? = nil
        /// What it gets: MCP servers, and connectors or skills switched off. Nil until the Mac has looked.
        var tools: [ToolChip]? = nil
        /// In a work thread held while the Mac is under pressure: "Waiting: Mac busy" (POST
        /// …/work/start-now starts it anyway).
        var pressureWaiting: String? = nil
        /// Auto-Resume mode for queued prompts in this session.
        var autoResumeQueued: Bool? = nil
        /// Non-nil when Auto-Resume paused because the last reply needed user input.
        var autoResumePausedReason: String? = nil
        var rateLimitRetry: RateLimitRetry? = nil
    }

    struct RateLimitRetry: Codable, Equatable {
        var requestID: UUID
        var backend: String
    }

    /// One tool a thread gets (or has switched off), as a chip.
    struct ToolChip: Codable, Hashable, Identifiable {
        var id: String { kind + ":" + name }
        var name: String
        /// "server", "connector" or "skill".
        var kind: String
        var isOn: Bool
    }

    // MARK: - Work threads (plans/work-threads.md)

    /// A work thread as its front thread shows it: a fresh thread in the same project, doing
    /// one task, that reports its result back.
    struct WorkThread: Codable, Identifiable, Hashable {
        var place: String? = nil
        /// The work thread's session.
        var id: UUID
        var title: String
        /// "working", "needsYou", "ready" (finished, its result reported) or "done" (marked
        /// complete: archived).
        var state: String
        /// The task it carries on the Desk.
        var task: UUID? = nil
        var backend: String
        var updatedAt: Date
        /// While it's working, the latest short status line: the step it's on, or what it said
        /// last when a turn ended with background work still going (progress, not its result).
        var status: String? = nil
    }

    /// POST /v1/chats/<id>/work (socket: operation "work", action "start"): a work thread for
    /// this front thread, started with `brief` as its first message, on the front thread's agent
    /// and model unless `agent` or `model` say otherwise. Answers the work thread's ChatDetail.
    struct WorkStartRequest: Codable {
        var place: String? = nil
        var title: String
        var brief: String
        var agent: String? = nil
        var model: String? = nil
    }

    /// A chat's settings and the choices for each, as on the Mac.
    struct ChatOptions: Codable, Hashable {
        /// "claude", "codex" or "gemini": who answers next.
        var backend: String
        /// The current model's id; for Codex, empty means Codex's default.
        var model: String
        /// Empty means the model's default.
        var effort: String
        var claudeModels: [ModelOption]
        var codexModels: [ModelOption]
        /// Modes for the current agent.
        var modes: [ModeOption]
        var mode: String
        /// No longer filled (presets are gone); older phones read an empty list.
        var presets: [PresetOption]
        var fastMode: Bool? = nil
        /// Open-weight models on the PC, run by the chat's agent; nil where they can't be picked
        /// (an older Mac).
        var openModels: [ModelOption]? = nil
        /// The open model in use; nil: the agent's own.
        var openModel: String? = nil
        /// Gemini's models (Antigravity CLI); nil from a Mac without Gemini.
        var geminiModels: [ModelOption]? = nil
        /// Amazon Bedrock models (Claude + non-Claude); nil when Bedrock isn't configured/enabled.
        var bedrockModels: [ModelOption]? = nil
        /// The Amazon Bedrock model ID in use; nil: the agent's own.
        var bedrockModel: String? = nil
    }

    struct ModelOption: Codable, Hashable, Identifiable {
        var id: String
        var name: String
        var detail: String
        /// Effort levels, weakest first; empty when the model has none.
        var efforts: [String]
        var defaultEffort: String?
    }

    struct ModeOption: Codable, Hashable, Identifiable {
        var id: String
        var title: String
        var detail: String
        var systemImage: String
        /// Can do anything without asking: shown in orange.
        var isUnrestricted: Bool
    }

    struct PresetOption: Codable, Hashable, Identifiable {
        var id: UUID
        var title: String
        var backend: String
        var isActive: Bool
        /// Older Macs' second name for it; newer ones fold it into the title.
        var nickname: String? = nil
        /// What it switches to: "Claude · Opus 5.5 · Medium".
        var summary: String? = nil
        /// Whose model it runs ("claude" for a Claude model through Codex); the agent otherwise.
        var provider: String? = nil
    }

    /// Hand a task from a chat to the other agent.
    struct SidequestRequest: Codable { var task: String }

    /// Change any of a chat's settings; leave the rest nil.
    struct SettingsRequest: Codable {
        var backend: String? = nil
        var model: String? = nil
        var effort: String? = nil
        var mode: String? = nil
        var preset: UUID? = nil
        var fastMode: Bool? = nil
        /// An open model on the PC; empty: back to the agent's own. Picking a model without
        /// this also leaves the open model.
        var openModel: String? = nil
        /// An Amazon Bedrock model ID; empty: back to the agent's own. Picking a model without
        /// this also leaves Bedrock.
        var bedrockModel: String? = nil
    }

    /// A new chat, in a Hub, Space, Studio, or on its own.
    struct NewChatRequest: Codable {
        var studio: UUID? = nil
        /// A Hub to start the thread in (Hub-root if `spaceFolder` is nil, or a Space thread).
        var hub: UUID? = nil
        /// Optional Space folder inside `hub` (starts a native Hub Space thread).
        var spaceFolder: String? = nil
        var backend: String? = nil
        /// A project's chat: the new chat is a Sidechat of it (same folder, its own history).
        var project: UUID? = nil
        /// A preset to start with (its agent, model and effort).
        var preset: UUID? = nil
        /// Settings chosen before starting (model, effort, permissions), applied after the preset.
        var settings: SettingsRequest? = nil
        /// The name you gave it; empty or missing: named from the first message, as before.
        var title: String? = nil
        /// Put on the Desk: the new chat carries a task, in the place it's made, named from
        /// its first message (DeskTaskRequest.follow). Older services ignore it.
        var desk: Bool? = nil
        /// Combined goal for the Desk task when `desk == true` (what done looks like together).
        var deskGoal: String? = nil
    }

    /// A model preset, for agents: its nickname and what it switches to.
    struct PresetInfo: Codable {
        var id: UUID
        var nickname: String?
        var title: String
        var backend: String
        var summary: String
    }

    struct RenameRequest: Codable {
        var title: String
    }

    /// One of the Mac's displays, in points, from the top left of them all; Mac Screen splits
    /// Screen Sharing's one picture with these (Screen Sharing doesn't report its displays).
    struct MacDisplay: Codable, Hashable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double
    }

    // MARK: - Hubs (plans/icm-hubs-and-context-tags.md, Phase 3)

    /// GET /v1/hubs: all active vertical Hubs and By Playbook views, with their Spaces,
    /// custom Space names/icons, Hub-scoped Agents, and thread memberships.
    struct HubList: Codable {
        var hubs: [HubSummary]
    }

    struct HubSummary: Codable, Identifiable, Hashable {
        var id: UUID
        var name: String
        /// `"vertical"` (a Hub folder) or `"tagBacked"` (By Playbook view).
        var kind: String
        var folder: String
        var tagSlug: String? = nil
        var summary: String? = nil
        var spaces: [HubSpaceSummary]
        var agentIDs: [UUID]? = nil
        /// All active thread IDs belonging to this Hub (Hub-root + Spaces, newest/attention first).
        var threadIDs: [UUID]

        var isPlaybookView: Bool { kind == "tagBacked" }
    }

    struct HubSpaceSummary: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var role: String? = nil
        var folder: String? = nil
        /// Custom SF Symbol name from SpaceIcons.json (when set).
        var iconSymbol: String? = nil
        /// Opaque revision key when the Space has a custom/detected image icon (/v1/hubs/space-icon?folder=...).
        var iconRevision: String? = nil
        /// Resolved Playbook display names attached to this Space.
        var playbooks: [String]? = nil
        /// Active thread IDs inside this Space.
        var threadIDs: [UUID]
    }

    /// GET / POST /v1/hubs/<id>/context: read or update a Hub or Space CONTEXT.md guide.
    struct HubContextDocument: Codable {
        var title: String
        var subtitle: String
        var path: String
        var content: String
    }

    struct HubContextUpdateRequest: Codable {
        var content: String
        var spaceFolder: String? = nil
    }

    // MARK: - The Desk (plans/front-desk.md)

    /// The Desk: what needs Shelby, requests waiting to be placed, and what's working. It
    /// never does work itself; starting a request opens a session in its Studio or project.
    /// Shown as a board (plans/desk-board.md): To do (`incoming`) · Working · Needs you ·
    /// Ready to mark complete · Done.
    struct Desk: Codable {
        var revision: Int
        /// What waits on Shelby, less what was silenced.
        var needsYou: [DeskWaiting]
        var incoming: [DeskRequest]
        var working: [DeskWorking]
        /// Waiting things silenced from the Desk, still waiting in their sessions (an approval
        /// stays pending). The Mac, which finds approvals in its own sessions, leaves these out.
        /// Nil from a service older than silencing.
        var silenced: [DeskWaiting]? = nil
        /// Sessions that finished their reply and ask nothing, newest first: to mark complete.
        /// Nil from a service older than the board.
        var ready: [DeskReady]? = nil
        /// Tasks marked complete from the board in the last week, newest first. Nil from a
        /// service older than the board.
        var done: [DeskDone]? = nil
        /// Every task linked to a thread (open, and done this week): which thread carries which
        /// task, for thread menus and the Mac's own Working. Nil from a service older than tasks.
        var linked: [DeskTask]? = nil
        /// The existing source-intake routine, not a separate sync engine.
        var sourcePull: DeskSourcePull? = nil
        /// Manual holds; nil from services that do not support hold/resume.
        var onHold: [DeskHeld]? = nil
        /// Sessions put on the Desk without a task (their questions show in Needs you; other
        /// sessions without a task don't). Nil from a service older than following.
        var followed: [UUID]? = nil
        /// The always-on Desk, while it's on; older Macs leave it out.
        var watch: DeskWatch? = nil
        /// Scoped Desk Agents; nil from services older than Agents.
        var agents: [DeskAgent]? = nil
    }

    /// A per-Agent background watcher (e.g. watching Outlook Web in Agent Browser, Apple Mail,
    /// or ClickUp) with customizable filtering, schedule, and delivery mode.
    struct DeskAgentWatcher: Codable, Identifiable, Equatable, Hashable, Sendable {
        var id: UUID = UUID()
        var name: String = "Email Watcher"
        var enabled: Bool = true
        /// "agentBrowserEmail", "appleMail", "assignedThreads", or "clickup".
        var kind: String = "agentBrowserEmail"
        /// "askInChat" (wake the Agent's chat to summarize and ask Shelby what to do) or
        /// "quietTriage" (update Desk cards quietly without pinging unless urgent).
        var mode: String = "askInChat"
        /// URL or saved site ID for Agent Browser (e.g. "https://outlook.cloud.microsoft/mail/inbox").
        var url: String = "https://outlook.cloud.microsoft/mail/inbox"
        /// Collect both Outlook folders independently, including mail already read elsewhere.
        var includeSent: Bool? = nil
        /// Email domain for Apple Mail (e.g. "usarchery.org") or optional account label.
        var account: String = ""
        /// Poll interval in minutes (1...1440).
        var intervalMinutes: Int = 5
        /// Optional active-hours window in local 24h time (nil = anytime).
        var activeStartHour: Int? = nil
        var activeEndHour: Int? = nil
        var weekdaysOnly: Bool = false
        /// Smart filter: skips newsletters, receipts, calendar auto-replies, and automated alerts
        /// before messaging Shelby.
        var smartFilter: Bool = true
        /// Only alert on unread messages (email watchers).
        var unreadOnly: Bool = true
        /// Always pass through and flag (names, emails, or domains).
        var vipSenders: [String] = []
        /// Always ignore locally with zero AI cost (names, emails, prefixes, or domains).
        var ignoreSenders: [String] = []
        /// Optional keywords that must match sender, subject, or snippet (empty = all non-ignored).
        var includeKeywords: [String] = []
        /// Plain-English guidance for smart filtering and how the Agent should ask Shelby.
        var filterPrompt: String = ""
        /// Live checkpoint status (populated in snapshots, not required when saving).
        var lastCheckedAt: Date? = nil
        var lastTriggeredAt: Date? = nil
        var lastProblem: String? = nil

        var kindLabel: String {
            switch kind {
            case "agentBrowserEmail": return includeSent == true ? "Outlook Inbox + Sent" : "Agent Browser Email"
            case "appleMail": return "Apple Mail"
            case "assignedThreads": return "Assigned Threads"
            case "clickup": return "ClickUp"
            default: return kind
            }
        }

        var modeLabel: String {
            if kind == "assignedThreads" {
                return mode == "quietTriage" ? "Sync silently only" : "Quiet sync · ask on follow-ups"
            }
            return mode == "quietTriage" ? "Quiet triage to Desk" : "Ask me in chat"
        }

        var summaryLine: String {
            let mins = max(1, intervalMinutes)
            let cadence = mins >= 60 && mins % 60 == 0
                ? "Every \(mins / 60)h"
                : "Every \(mins)m"
            var parts: [String] = [kindLabel, cadence]
            if kind == "assignedThreads" {
                parts.append(mode == "quietTriage" ? "Silent sync" : "Ask on follow-ups")
            } else {
                if smartFilter { parts.append("Smart filter") }
                parts.append(mode == "quietTriage" ? "Quiet triage" : "Ask in chat")
            }
            return parts.joined(separator: " · ")
        }

        mutating func useOutlookSweep() {
            includeSent = true
            intervalMinutes = 20
            activeStartHour = 7
            activeEndHour = 19
            unreadOnly = false
        }

        static func defaultOutlookEmail(name: String = "Email Watcher") -> DeskAgentWatcher {
            DeskAgentWatcher(
                name: name,
                enabled: true,
                kind: "agentBrowserEmail",
                mode: "askInChat",
                url: "https://outlook.cloud.microsoft/mail/inbox",
                account: "",
                intervalMinutes: 5,
                weekdaysOnly: false,
                smartFilter: true,
                unreadOnly: true
            )
        }

        static func defaultAssignedThreads(name: String = "Assigned Threads") -> DeskAgentWatcher {
            DeskAgentWatcher(
                name: name,
                enabled: true,
                kind: "assignedThreads",
                mode: "askInChat",
                url: "",
                account: "",
                intervalMinutes: 30,
                weekdaysOnly: false,
                smartFilter: true,
                unreadOnly: false
            )
        }
    }

    /// One assigned Studio or Project belonging to a Desk Agent.
    struct DeskAgentScope: Codable, Identifiable, Equatable, Hashable, Sendable {
        /// "studio" or "project".
        var kind: String
        /// Studio UUID string, project folder path, or nil (fallback match by label).
        var scopeID: String? = nil
        var label: String

        var id: String { "\(kind):\(scopeID ?? label.lowercased())" }
    }

    /// A scoped Desk Agent: owns one or more Studios/Projects, or General work on the shared Desk.
    struct DeskAgent: Codable, Identifiable, Equatable, Hashable {
        var id: UUID
        var name: String
        /// Primary scope kind: "studio", "project", or "general" (kept for backwards compatibility).
        var scopeKind: String
        /// Primary Studio UUID string, project folder path, or nil for general.
        var scopeID: String? = nil
        var scopeLabel: String
        /// All assigned Studios and Projects. Empty/nil with `scopeKind == "general"` means General (all).
        var scopes: [DeskAgentScope]? = nil
        var sessionID: UUID
        /// Default model backend for this agent & its runs ("claude", "codex", "gemini").
        var backend: String? = nil
        var model: String? = nil
        var effort: String? = nil
        var enabled: Bool = true
        var createdAt: Date = Date()
        var lastCheckedAt: Date? = nil
        var lastSummary: String? = nil
        /// Live snapshot metadata (not persisted in desk.json).
        var isRunning: Bool? = nil
        var automationCount: Int? = nil
        var instructions: String? = nil
        /// Timestamp of the Agent's profile picture (`avatar.png`), nil when unset.
        var avatarUpdatedAt: Date? = nil
        /// Per-Agent background watchers (email, Assigned Threads, etc.) with custom parameters.
        var watchers: [DeskAgentWatcher]? = nil
        /// Optional canonical skill slug assigned to the Agent card's one-tap quick-action button.
        /// When nil, no resting "Check now" button is shown on the card.
        var quickSkillID: String? = nil
        /// Live display name for `quickSkillID` (resolved from SkillCatalog; not persisted in desk.json).
        var quickSkillName: String? = nil

        /// Resolved assigned scopes (falls back to legacy single `scopeKind`/`scopeID`/`scopeLabel`).
        var effectiveScopes: [DeskAgentScope] {
            if let scopes, !scopes.isEmpty { return scopes }
            if scopeKind == "studio" || scopeKind == "project" {
                let lbl = scopeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                return [DeskAgentScope(kind: scopeKind, scopeID: scopeID, label: lbl.isEmpty ? name : lbl)]
            }
            return []
        }

        var isGeneralScope: Bool { effectiveScopes.isEmpty }
        var primaryScope: DeskAgentScope? { effectiveScopes.first }

        /// Compact subtitle for Agent cards (e.g. "USA Archery" or "USA Archery · +2").
        var displayScopeLabel: String {
            let list = effectiveScopes
            if list.isEmpty { return "General" }
            if list.count == 1 { return list[0].label }
            return "\(list[0].label) · +\(list.count - 1)"
        }

        /// Full comma-separated scope list for tooltips, prompts, and search.
        var allScopesLabel: String {
            let list = effectiveScopes
            if list.isEmpty { return "General" }
            return list.map(\.label).joined(separator: ", ")
        }

        /// Primary scope key for consistent tint assignment across cards.
        var primaryScopeColorKey: String {
            primaryScope?.label ?? scopeLabel
        }

        /// Whether any of this Agent's assigned scopes matches a place by name or Studio UUID.
        func matchesPlaceName(_ placeName: String, placeID: UUID? = nil) -> Bool {
            for scope in effectiveScopes {
                if scope.label.caseInsensitiveCompare(placeName) == .orderedSame { return true }
                if let placeID, scope.kind == "studio", scope.scopeID == placeID.uuidString { return true }
            }
            return false
        }
    }

    struct DeskAgentCreateRequest: Codable {
        var name: String
        /// "studio", "project", or "general".
        var scopeKind: String = "general"
        var scopeID: String? = nil
        var scopeLabel: String? = nil
        /// Optional multi-scope list (Studios and Projects). When non-empty, supersedes single scope fields.
        var scopes: [DeskAgentScope]? = nil
        var backend: String? = nil
        var model: String? = nil
        var effort: String? = nil
        var instructions: String? = nil
        /// Optionally reuse an existing session (for migrating USAA Updates, etc.).
        var existingSessionID: UUID? = nil
        var watchers: [DeskAgentWatcher]? = nil
    }

    struct DeskAgentUpdateRequest: Codable {
        var name: String? = nil
        var scopeKind: String? = nil
        var scopeID: String? = nil
        var scopeLabel: String? = nil
        /// When set: empty array sets General; non-empty sets the exact assigned Studios/Projects.
        var scopes: [DeskAgentScope]? = nil
        var backend: String? = nil
        var model: String? = nil
        var effort: String? = nil
        var enabled: Bool? = nil
        var instructions: String? = nil
        var watchers: [DeskAgentWatcher]? = nil
        /// Set to a skill slug to assign the quick-action button, or "" to clear and hide it.
        var quickSkillID: String? = nil
    }

    struct SkillSummary: Codable, Identifiable, Equatable, Hashable, Sendable {
        var id: String
        var name: String
        var description: String
        var categories: [String]
    }

    struct DeskAgentMemoryFile: Codable, Identifiable, Hashable {
        var path: String
        var content: String
        var updatedAt: Date? = nil
        var id: String { path }
    }

    struct DeskAgentMemory: Codable {
        var agentID: UUID
        var directory: String
        var files: [DeskAgentMemoryFile]
    }

    struct DeskAgentMemoryWriteRequest: Codable {
        var path: String
        var content: String
    }

    struct DeskAgentAvatarRequest: Codable {
        var data: Data
    }

    struct DeskTaskUpdateRequest: Codable {
        var title: String? = nil
        var note: String? = nil
        var appendNote: String? = nil
        var goal: String? = nil
        var place: String? = nil
        var hold: Bool? = nil
        var holdReason: String? = nil
        var resume: Bool? = nil
        var agentID: UUID? = nil
        var agentNote: String? = nil

        enum CodingKeys: String, CodingKey {
            case title, note, appendNote, goal, place, hold, holdReason, resume
            case agentID, agentNote, assistantID, assistantNote
        }

        init(
            title: String? = nil, note: String? = nil, appendNote: String? = nil,
            goal: String? = nil, place: String? = nil, hold: Bool? = nil,
            holdReason: String? = nil, resume: Bool? = nil,
            agentID: UUID? = nil, agentNote: String? = nil
        ) {
            self.title = title; self.note = note; self.appendNote = appendNote
            self.goal = goal; self.place = place; self.hold = hold
            self.holdReason = holdReason; self.resume = resume
            self.agentID = agentID; self.agentNote = agentNote
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try c.decodeIfPresent(String.self, forKey: .title)
            note = try c.decodeIfPresent(String.self, forKey: .note)
            appendNote = try c.decodeIfPresent(String.self, forKey: .appendNote)
            goal = try c.decodeIfPresent(String.self, forKey: .goal)
            place = try c.decodeIfPresent(String.self, forKey: .place)
            hold = try c.decodeIfPresent(Bool.self, forKey: .hold)
            holdReason = try c.decodeIfPresent(String.self, forKey: .holdReason)
            resume = try c.decodeIfPresent(Bool.self, forKey: .resume)
            agentID = try c.decodeIfPresent(UUID.self, forKey: .agentID) ?? c.decodeIfPresent(UUID.self, forKey: .assistantID)
            agentNote = try c.decodeIfPresent(String.self, forKey: .agentNote) ?? c.decodeIfPresent(String.self, forKey: .assistantNote)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(title, forKey: .title)
            try c.encodeIfPresent(note, forKey: .note)
            try c.encodeIfPresent(appendNote, forKey: .appendNote)
            try c.encodeIfPresent(goal, forKey: .goal)
            try c.encodeIfPresent(place, forKey: .place)
            try c.encodeIfPresent(hold, forKey: .hold)
            try c.encodeIfPresent(holdReason, forKey: .holdReason)
            try c.encodeIfPresent(resume, forKey: .resume)
            try c.encodeIfPresent(agentID, forKey: .agentID)
            try c.encodeIfPresent(agentNote, forKey: .agentNote)
        }
    }

    struct DeskSuggestDoneRequest: Codable {
        var reason: String
        var agentID: UUID? = nil

        enum CodingKeys: String, CodingKey { case reason, agentID, assistantID }

        init(reason: String, agentID: UUID? = nil) {
            self.reason = reason
            self.agentID = agentID
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            reason = try c.decode(String.self, forKey: .reason)
            agentID = try c.decodeIfPresent(UUID.self, forKey: .agentID) ?? c.decodeIfPresent(UUID.self, forKey: .assistantID)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(reason, forKey: .reason)
            try c.encodeIfPresent(agentID, forKey: .agentID)
        }
    }

    struct DeskHeld: Codable, Identifiable, Hashable {
        /// The task, not its linked thread.
        var id: UUID
        var text: String
        var heldAt: Date
        var place: String? = nil
        var chatID: UUID? = nil
        var note: String? = nil
        /// Combined goal for this task (what done looks like together).
        var goal: String? = nil
        /// Why it's held: "response" when waiting for someone's reply; nil for a plain hold.
        var reason: String? = nil
        var isWaitingForResponse: Bool { reason == "response" }
        /// "Waiting for response" or "On hold": the card's label.
        var label: String { isWaitingForResponse ? "Waiting for response" : "On hold" }
        var agentID: UUID? = nil
        var agentName: String? = nil
        var lastUpdatedByAgentAt: Date? = nil
        var lastAgentNote: String? = nil
        var suggestedDoneReason: String? = nil
        /// Subject or label of a ready-to-send ```draft / ```email block in the latest reply, if any.
        var draftTitle: String? = nil
    }

    /// The always-on Desk's state (plans/always-on-desk.md): what it watches, when each source
    /// was last checked and any problem, what's waiting, and the next digest. Nil when off.
    struct DeskWatch: Codable, Equatable {
        struct Source: Codable, Equatable {
            var name: String
            var lastChecked: Date?
            var problem: String?
        }
        var sources: [Source]
        var pending: Int
        var running: Bool
        var nextDigest: Date?
        var changesToday: Int
    }

    struct DeskSourcePull: Codable, Equatable {
        var routineID: UUID? = nil
        /// When the last pull was requested; this is not a successful coverage watermark.
        var lastRequestedAt: Date? = nil
        var threadID: UUID? = nil
        var isRunning = false
        var needsYou = false
        var result: DeskIngestResult? = nil
        var problem: String? = nil
    }

    /// A source agent submits individual requests, never a prose report to parse later.
    struct DeskIngestion: Codable {
        var items: [DeskAddRequest]
        var updates: [DeskOriginReport]
        var unavailable: [String]
    }

    struct DeskIngestResult: Codable, Equatable {
        var finishedAt: Date
        var added: [UUID]
        var updated: [UUID]
        var unavailable: [String]
        var fingerprint: String? = nil
        var complete: Bool { unavailable.isEmpty }
        var summary: String { "\(added.count) added · \(updated.count) updated" }
    }

    // MARK: Project issue boards (plans/project-issues.md)

    /// A project's internal issue board: its issues, grouped by game when the project has a
    /// game catalog (catalog/games.json, as PlayCase Arcade does), else under General.
    struct IssueBoard: Codable {
        /// The project's folder, which keys the board.
        var project: String
        var projectName: String
        /// The project's games, catalog order; empty for a project without a catalog.
        var games: [IssueGame]
        var issues: [ProjectIssue]
        var revision: Int
    }

    struct IssueGame: Codable, Hashable, Identifiable {
        var id: String
        var title: String
        /// The game's preview picture on the Mac, when the catalog names one.
        var image: String? = nil
    }

    struct ProjectIssue: Codable, Hashable, Identifiable {
        var id: UUID
        /// #1, #2… within the project.
        var number: Int
        var title: String
        var notes: String? = nil
        /// A catalog game's id; nil is General.
        var game: String? = nil
        /// "bug", "feature" or "polish".
        var type: String
        /// "low", "normal" or "high".
        var priority: String
        /// "open", "inProgress", "review" or "done". Linked to a thread, it follows the thread:
        /// working or waiting on you is In progress, finished is Review, archived is Done.
        var status: String
        /// The linked thread is waiting on Shelby (shown on the card).
        var needsYou: Bool? = nil
        var attachments: [IssueAttachment] = []
        /// The thread working on it.
        var chatID: UUID? = nil
        var chatTitle: String? = nil
        /// Who filed it: "you", "claude", "codex".
        var createdBy: String
        var createdAt: Date
        var updatedAt: Date
    }

    struct IssueAttachment: Codable, Hashable {
        var name: String
        /// The copy kept with the issue, on the Mac.
        var path: String
        var mediaType: String
    }

    /// Socket op "issues" (and /v1/issues): a new issue on the project of `chatID`'s session
    /// (or the body's `project`, a folder).
    struct IssueAddRequest: Codable {
        var chatID: UUID? = nil
        var title: String
        var notes: String? = nil
        var game: String? = nil
        var type: String? = nil
        var priority: String? = nil
        /// Files on the Mac to attach (copied in).
        var attachments: [String]? = nil
    }

    /// Changes to an issue; nil fields stay as they are. `status` moves an issue that isn't
    /// linked to a thread; "" for `game` files it under General.
    struct IssueUpdateRequest: Codable {
        var title: String? = nil
        var notes: String? = nil
        var game: String? = nil
        var type: String? = nil
        var priority: String? = nil
        var status: String? = nil
    }

    /// Status of an open Desk card linked to a session, shown on Activity cards across Mac and iOS/Duo.
    /// Raw values match `DeskStatusBadge` ("needsYou", "working", "ready", "waiting", "todo").
    enum DeskCardStatus: String, Codable, Equatable, Hashable, Sendable {
        case needsYou
        case working
        case ready
        case waiting
        case todo

        var shortLabel: String {
            switch self {
            case .needsYou: "Needs you"
            case .working: "Working"
            case .ready: "Ready"
            case .waiting: "Waiting"
            case .todo: "To do"
            }
        }

        var accessibilityLabel: String {
            switch self {
            case .waiting: "Waiting for response"
            default: shortLabel
            }
        }

        /// Derives an open Desk status from a `Companion.Desk` snapshot for a given session ID.
        /// Returns nil when the session has no open linked Desk task.
        static func status(for chatID: UUID, in desk: Companion.Desk?, isRunning: Bool = false) -> DeskCardStatus? {
            guard let desk,
                  let openTask = desk.linked?.first(where: { $0.chatID == chatID && $0.completedAt == nil }) else {
                return nil
            }
            if desk.onHold?.contains(where: { $0.id == openTask.id || $0.chatID == chatID }) == true {
                return .waiting
            }
            if desk.needsYou.contains(where: { $0.chatID == chatID }) {
                return .needsYou
            }
            if isRunning || desk.working.contains(where: { $0.id == chatID }) {
                return .working
            }
            return .ready
        }
    }

    /// A task linked to its thread (plans/work-threads.md). One task per thread, one thread per task.
    struct DeskTask: Codable, Identifiable, Hashable {
        var id: UUID
        var text: String
        var chatID: UUID
        /// Host computer where `chatID` runs when different from the Desk host (e.g. "MacBook").
        var chatHost: String? = nil
        /// Combined goal for this task (what done looks like together).
        var goal: String? = nil
        /// When it was marked complete (its thread archived); nil while open.
        var completedAt: Date? = nil
    }

    /// A session waiting on Shelby, with what it asks.
    struct DeskWaiting: Codable, Identifiable, Hashable {
        /// The waiting item (an approval, a plan or questions); the session's id when it's
        /// waiting on a reply in plain text.
        var id: UUID
        var chatID: UUID
        /// The session's name as the session list shows it: its worktree's branch, its
        /// project's name, or its own title.
        var title: String
        /// The session's Studio or project, if it has one.
        var place: String?
        /// "approval", "plan", "questions" or "reply".
        var kind: String
        /// What it asks, short.
        var text: String
        var questions: [Question]? = nil
        /// The session's own title, when `title` is its project's or branch's name.
        var subtitle: String? = nil
        /// An approval's exact command or files, as its session's card shows them. Nil for
        /// plans, questions and replies, and from a service older than it.
        var detail: String? = nil
        /// The task its thread carries, and what it says; nil: a thread that isn't a task
        /// (shown here only because it needs you), or a service older than tasks.
        var task: UUID? = nil
        var taskText: String? = nil
        /// Combined goal for this task (what done looks like together).
        var goal: String? = nil
        /// Where it came from (a ClickUp task, an email) and whether that agrees with the board
        /// (plans/source-linked-tasks.md). Nil when it has no source, or from an older service.
        var origin: DeskOrigin? = nil
        var check: DeskOriginCheck? = nil
        /// Started by itself: its task was scored able to run without Shelby (plans/desk-confidence.md).
        var autoStarted: Bool? = nil
        var agentID: UUID? = nil
        var agentName: String? = nil
        var lastUpdatedByAgentAt: Date? = nil
        var lastAgentNote: String? = nil
        var suggestedDoneReason: String? = nil
        /// Subject or label of a ready-to-send ```draft / ```email block in the latest reply, if any.
        var draftTitle: String? = nil
    }

    /// Where work goes: a Studio, a project (its work starts as a Sidechat of it), or loose.
    struct DeskPlace: Codable, Hashable, Identifiable {
        /// "studio", "project" or "loose".
        var kind: String
        /// The Studio's id, or the project's own session id; nil for loose.
        var id: UUID?
        var name: String
        /// What belongs there: the Studio's instructions or the project's brief.
        var detail: String? = nil
    }

    /// Filtering the Desk board by a Studio/project tag, a multi-scope Agent group, or Untagged.
    enum DeskTagFilter: Hashable {
        case all
        case place(String)
        case places(label: String, names: [String])
        case untagged

        static func forAgent(_ agent: DeskAgent) -> DeskTagFilter {
            let scopes = agent.effectiveScopes
            if scopes.isEmpty { return .all }
            if scopes.count == 1 { return .place(scopes[0].label) }
            return .places(label: agent.name, names: scopes.map(\.label))
        }

        static func tag(for place: DeskPlace?) -> String? {
            guard let place, place.kind != "loose" else { return nil }
            let trimmed = place.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        static func tag(for placeName: String?) -> String? {
            guard let placeName else { return nil }
            let trimmed = placeName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.caseInsensitiveCompare("Loose session") == .orderedSame { return nil }
            return trimmed
        }

        func matches(_ placeName: String?) -> Bool {
            let normalized = Self.tag(for: placeName)
            switch self {
            case .all: return true
            case .place(let target): return normalized?.caseInsensitiveCompare(target) == .orderedSame
            case .places(_, let names):
                guard let normalized else { return false }
                return names.contains { normalized.caseInsensitiveCompare($0) == .orderedSame }
            case .untagged: return normalized == nil
            }
        }

        func matches(_ place: DeskPlace?) -> Bool {
            matches(Self.tag(for: place))
        }

        var title: String {
            switch self {
            case .all: "All"
            case .place(let name): name
            case .places(let label, _): label
            case .untagged: "Untagged"
            }
        }
    }

    /// Work waiting to be placed and started.
    struct DeskRequest: Codable, Identifiable, Hashable {
        var id: UUID
        var text: String
        /// Who asked: "you" (typed at the Desk) or "claude" (the connector); more sources later.
        var source: String
        var createdAt: Date
        /// Where the Desk suggests it goes; nil when nothing clearly fits.
        var proposed: DeskPlace?
        /// A line from the asker (why that place, or the plan).
        var note: String? = nil
        /// Combined goal for this task (what done looks like together—not an autonomous agent prompt).
        var goal: String? = nil
        /// Where it came from (a ClickUp task, an email) and whether that agrees with the board
        /// (plans/source-linked-tasks.md). Nil when it has no source, or from an older service.
        var origin: DeskOrigin? = nil
        var check: DeskOriginCheck? = nil
        /// Can an agent prepare it for review without Shelby? Nil until it's scored.
        var confidence: DeskConfidence? = nil
        /// Found by a Desk check and waiting for Shelby's approval: Start approves it.
        var suggested: Bool? = nil
        var agentID: UUID? = nil
        var agentName: String? = nil
        var lastUpdatedByAgentAt: Date? = nil
        var lastAgentNote: String? = nil
        var suggestedDoneReason: String? = nil
        /// Subject or label of a ready-to-send ```draft / ```email block in the latest reply, if any.
        var draftTitle: String? = nil
    }

    /// The Desk's rubric (plans/desk-confidence.md): Yes when an agent can prepare a useful
    /// reviewable result without Shelby; No names a blocker to preparation. Final outbound
    /// approval is separate and is never granted by this score.
    struct DeskConfidence: Codable, Hashable {
        var canRunAlone: Bool
        var reason: String
        /// Who scored it: the agent that added it ("claude", "codex"), or "quick pass".
        var by: String? = nil
        var at: Date? = nil
    }

    struct DeskWorking: Codable, Identifiable, Hashable {
        var id: UUID
        /// Named as in DeskWaiting.
        var title: String
        var place: String?
        var subtitle: String? = nil
        /// What it's doing now (the step it's on, or that it's thinking), short. Nil from a
        /// service older than the board.
        var activity: String? = nil
        /// When its reply started.
        var since: Date? = nil
        /// The task it's doing (Working shows only threads that carry one).
        var task: UUID? = nil
        var taskText: String? = nil
        /// Combined goal for this task (what done looks like together).
        var goal: String? = nil
        /// Where it came from (a ClickUp task, an email) and whether that agrees with the board
        /// (plans/source-linked-tasks.md). Nil when it has no source, or from an older service.
        var origin: DeskOrigin? = nil
        var check: DeskOriginCheck? = nil
        /// Started by itself: its task was scored able to run without Shelby (plans/desk-confidence.md).
        var autoStarted: Bool? = nil
        var agentID: UUID? = nil
        var agentName: String? = nil
        var lastUpdatedByAgentAt: Date? = nil
        var lastAgentNote: String? = nil
        var suggestedDoneReason: String? = nil
        /// Subject or label of a ready-to-send ```draft / ```email block in the latest reply, if any.
        var draftTitle: String? = nil
    }

    /// A task whose thread finished its reply and asks nothing: Ready to mark complete. Only
    /// threads that carry a task (plans/work-threads.md), however long ago they finished.
    /// Silencing it (DeskSilenceRequest with its id and text) hides it until something new
    /// happens in it.
    struct DeskReady: Codable, Identifiable, Hashable {
        /// The session.
        var id: UUID
        /// Named as in DeskWaiting.
        var title: String
        var place: String?
        var subtitle: String? = nil
        /// What its last reply says, its first sentence.
        var text: String
        var finishedAt: Date
        var task: UUID? = nil
        var taskText: String? = nil
        /// Combined goal for this task (what done looks like together).
        var goal: String? = nil
        /// What its last reply made or points to, for review: images and files it names or
        /// attached, and web links (a published page, a ClickUp task). At most six.
        var assets: [DeskAsset]? = nil
        /// Where it came from (a ClickUp task, an email) and whether that agrees with the board
        /// (plans/source-linked-tasks.md). Nil when it has no source, or from an older service.
        var origin: DeskOrigin? = nil
        var check: DeskOriginCheck? = nil
        /// Started by itself: its task was scored able to run without Shelby (plans/desk-confidence.md).
        var autoStarted: Bool? = nil
        var agentID: UUID? = nil
        var agentName: String? = nil
        var lastUpdatedByAgentAt: Date? = nil
        var lastAgentNote: String? = nil
        var suggestedDoneReason: String? = nil
        /// Subject or label of a ready-to-send ```draft / ```email block in the latest reply, if any.
        var draftTitle: String? = nil
    }

    struct DeskAsset: Codable, Hashable {
        /// "image", "file" or "link".
        var kind: String
        var title: String
        /// A file's path on the Mac; nil for a link.
        var path: String? = nil
        /// A link's address; nil for a file.
        var url: String? = nil
    }

    /// A task marked complete (its thread archived, from the board or elsewhere); Reopen
    /// unarchives the thread and reopens the task.
    struct DeskDone: Codable, Identifiable, Hashable {
        /// The session.
        var id: UUID
        /// Named as in DeskWaiting.
        var title: String
        var place: String?
        var subtitle: String? = nil
        var completedAt: Date
        var task: UUID? = nil
        var taskText: String? = nil
        /// Combined goal for this task (what done looks like together).
        var goal: String? = nil
        /// Where it came from (a ClickUp task, an email) and whether that agrees with the board
        /// (plans/source-linked-tasks.md). Nil when it has no source, or from an older service.
        var origin: DeskOrigin? = nil
        var check: DeskOriginCheck? = nil
        /// Started by itself: its task was scored able to run without Shelby (plans/desk-confidence.md).
        var autoStarted: Bool? = nil
    }

    /// Where a task came from: a ClickUp task or an email (plans/source-linked-tasks.md). Its
    /// status is what an agent last reported (`desk source`); the app never reads ClickUp or
    /// mail itself.
    struct DeskOrigin: Codable, Hashable {
        /// "clickup" or "email".
        var kind: String
        /// The ClickUp task's id, or the email's message id.
        var id: String
        var url: String? = nil
        /// The ClickUp task's name, or the email's subject.
        var title: String? = nil
        /// As last reported: ClickUp's status ("in progress", "complete"); an email's "new reply",
        /// "waiting on them" or "answered".
        var status: String? = nil
        var checkedAt: Date? = nil
        /// An email's newest unanswered reply: who wrote it, and when.
        var replyFrom: String? = nil
        var replyAt: Date? = nil

        /// "ClickUp" or "Email".
        var sourceName: String { kind == "email" ? "Email" : "ClickUp" }
        /// The pill: "In progress", "New reply from Lauren"; "Not checked yet" before any report.
        var statusText: String {
            guard let status, !status.isEmpty else { return "Not checked yet" }
            let shown = status.prefix(1).uppercased() + status.dropFirst()
            return kind == "email" && status.lowercased() == "new reply" ? shown + (replyFrom.map { " from " + $0 } ?? "") : shown
        }
        /// The pill's color, from the status's words (ClickUp statuses are each list's own).
        var statusTone: DeskOriginTone {
            guard let status = status?.lowercased(), !status.isEmpty else { return .unknown }
            func has(_ words: String...) -> Bool { words.contains { status.contains($0) } }
            if has("complete", "done", "closed", "approved", "answered", "shipped") { return .done }
            if has("review", "proof", "feedback", "new reply") { return .review }
            if has("block", "hold", "stuck", "waiting") { return .blocked }
            if has("progress", "working", "doing", "active", "started") { return .active }
            return .waiting
        }
        /// The link's words: "Open in ClickUp" (or the task's name there), "Open email".
        var linkText: String {
            if let title, !title.isEmpty { return title }
            return kind == "email" ? "Open email" : "Open in ClickUp"
        }
    }

    /// A session named from its first message is cut short ("Prepare a checklist of required
    /// policies for…"). When its task says the same thing in full, a card shows that instead.
    static func deskTitle(_ title: String, task: String?) -> String {
        let cut = title.hasSuffix("\u{2026}") ? String(title.dropLast()) : title.hasSuffix("...") ? String(title.dropLast(3)) : nil
        guard let cut, let task, task.count > cut.count,
              task.lowercased().hasPrefix(cut.trimmingCharacters(in: .whitespaces).lowercased()) else { return title }
        return task
    }

    /// Desk cards are accordions: the title and the actions, and the rest once opened. Which
    /// ones are open is kept in preferences (`key`), as ids joined by commas, newest last.
    enum DeskCardExpansion {
        static let key = "deskExpandedCards"
        static func isOpen(_ id: UUID, in stored: String) -> Bool { stored.contains(id.uuidString) }
        static func toggled(_ id: UUID, in stored: String) -> String {
            var ids = stored.split(separator: ",").map(String.init)
            if let index = ids.firstIndex(of: id.uuidString) { ids.remove(at: index) } else { ids.append(id.uuidString) }
            return ids.suffix(80).joined(separator: ",")
        }
    }

    /// How a Desk card shows a task's source: its status as a pill, and a link to open it.
    enum DeskOriginTone { case done, review, active, waiting, blocked, unknown }

    /// The source disagreeing with where the task is on the board. Warns, never blocks; nothing
    /// changes outside Chatterbox without Shelby's tap.
    struct DeskOriginCheck: Codable, Hashable {
        /// What disagrees, as the card says it ("ClickUp says Complete").
        var warning: String
        /// The change to offer in the source ("Mark the ClickUp task complete"); a tap asks the
        /// task's thread (or an agent) to make it.
        var writeBack: String? = nil
        /// "done": the source is finished; moving the task to Done would match it.
        var match: String? = nil
    }

    /// Socket action "origin" (agents may), POST /v1/desk/origin: what a task's source says now.
    /// `ref` names it ("clickup:<id or url>", "email:<message id>"), or `task` the task's id.
    /// When `resume` is true and the task is On hold, clears the hold so it returns to Review / To do.
    struct DeskOriginReport: Codable {
        var ref: String? = nil
        var task: UUID? = nil
        var status: String
        var title: String? = nil
        var url: String? = nil
        var replyFrom: String? = nil
        var resume: Bool? = nil
    }

    /// POST /v1/desk/complete (socket: action "complete"): archives the session, completing the
    /// task it carries (into Done). POST /v1/desk/reopen (socket: action "reopen"): unarchives
    /// it and reopens its task. POST /v1/desk/dismiss-done (socket: action "dismissDone"):
    /// hides a completed card from Done without touching its archived session. All answer the Desk.
    struct DeskSessionRequest: Codable {
        var chatID: UUID
    }

    /// POST /v1/desk/clear-done (socket: action "clearDone"): dismisses all completed cards
    /// listed in `ids` (or every card in Done when `ids` is nil or empty) without touching their
    /// archived sessions. Answers the Desk.
    struct DeskClearDoneRequest: Codable {
        var ids: [UUID]? = nil
    }

    /// POST /v1/desk/<task id>/link (socket: action "link", with `id`): the task is done in that
    /// thread. A thread carrying another open task is refused (409) unless `replace`: then that
    /// task goes back to To do. POST /v1/desk/<task id>/unlink (socket: "unlink"): back to To do.
    /// Both answer the Desk.
    struct DeskLinkRequest: Codable {
        var chatID: UUID
        var replace: Bool? = nil
    }

    /// POST /v1/desk/task (socket: action "makeTask"): Make this a task: a new task, already
    /// linked to the thread, named `text` or else the thread's title. Answers the Desk.
    struct DeskTaskRequest: Codable {
        var chatID: UUID
        var text: String? = nil
        /// A new thread put on the Desk as it's made: the task keeps the thread's name, named
        /// from its first message (and renamed with the thread). Older services ignore it.
        var follow: Bool? = nil
        /// Optional context line (links, IDs, deadlines) attached to the linked task.
        var note: String? = nil
        /// Combined goal for this task (what done looks like together).
        var goal: String? = nil
        /// Optional Studio or project name to tag the task with (defaults to the thread's own place).
        var place: String? = nil
        /// Optional source reference ("clickup:<id or url>" or "email:<message id>").
        var origin: String? = nil
        var originTitle: String? = nil
        var originURL: String? = nil
        /// Host computer where `chatID` runs when forwarded from a peer Mac (e.g. "MacBook").
        var chatHost: String? = nil
    }

    /// POST /v1/desk/<task id>/goal (socket: action "setGoal", with `id`): sets or clears the
    /// combined goal on an open Desk task. Answers the Desk.
    struct DeskGoalRequest: Codable {
        var goal: String? = nil
    }

    /// POST /v1/desk: a new request. `place` names a Studio or project to propose instead of
    /// the Desk's own guess; `placeID`/`placeKind` pin the exact Studio or project when chosen from a picker.
    struct DeskAddRequest: Codable {
        var text: String
        var source: String? = nil
        var place: String? = nil
        var placeID: UUID? = nil
        var placeKind: String? = nil
        var note: String? = nil
        /// Combined goal for this task (what done looks like together—never auto-starts without Shelby).
        var goal: String? = nil
        /// Where it came from: "clickup:<id or url>", "email:<message id>", or a ClickUp link.
        var origin: String? = nil
        /// The ClickUp task's name or the email's subject.
        var originTitle: String? = nil
        /// A verified browser link to the original email or task, preserved by the importer.
        var originURL: String? = nil
        /// The rubric's answer from whoever adds it: "yes" (an agent can finish it without
        /// Shelby) or "no", with the reason. Without one, a quick pass scores it.
        var confidence: String? = nil
        var reason: String? = nil
        /// Desk Agent that created this request (from CHATTERBOX_AGENT_ID); forces To do (never auto-starts).
        var agentID: UUID? = nil
        var agentNote: String? = nil

        enum CodingKeys: String, CodingKey {
            case text, source, place, placeID, placeKind, note, goal, origin, originTitle, originURL, confidence, reason
            case agentID, agentNote, assistantID, assistantNote
        }

        init(
            text: String, source: String? = nil, place: String? = nil, placeID: UUID? = nil,
            placeKind: String? = nil, note: String? = nil, goal: String? = nil,
            origin: String? = nil, originTitle: String? = nil, originURL: String? = nil,
            confidence: String? = nil, reason: String? = nil,
            agentID: UUID? = nil, agentNote: String? = nil
        ) {
            self.text = text; self.source = source; self.place = place; self.placeID = placeID
            self.placeKind = placeKind; self.note = note; self.goal = goal
            self.origin = origin; self.originTitle = originTitle; self.originURL = originURL
            self.confidence = confidence; self.reason = reason
            self.agentID = agentID; self.agentNote = agentNote
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = try c.decode(String.self, forKey: .text)
            source = try c.decodeIfPresent(String.self, forKey: .source)
            place = try c.decodeIfPresent(String.self, forKey: .place)
            placeID = try c.decodeIfPresent(UUID.self, forKey: .placeID)
            placeKind = try c.decodeIfPresent(String.self, forKey: .placeKind)
            note = try c.decodeIfPresent(String.self, forKey: .note)
            goal = try c.decodeIfPresent(String.self, forKey: .goal)
            origin = try c.decodeIfPresent(String.self, forKey: .origin)
            originTitle = try c.decodeIfPresent(String.self, forKey: .originTitle)
            originURL = try c.decodeIfPresent(String.self, forKey: .originURL)
            confidence = try c.decodeIfPresent(String.self, forKey: .confidence)
            reason = try c.decodeIfPresent(String.self, forKey: .reason)
            agentID = try c.decodeIfPresent(UUID.self, forKey: .agentID) ?? c.decodeIfPresent(UUID.self, forKey: .assistantID)
            agentNote = try c.decodeIfPresent(String.self, forKey: .agentNote) ?? c.decodeIfPresent(String.self, forKey: .assistantNote)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(source, forKey: .source)
            try c.encodeIfPresent(place, forKey: .place)
            try c.encodeIfPresent(placeID, forKey: .placeID)
            try c.encodeIfPresent(placeKind, forKey: .placeKind)
            try c.encodeIfPresent(note, forKey: .note)
            try c.encodeIfPresent(goal, forKey: .goal)
            try c.encodeIfPresent(origin, forKey: .origin)
            try c.encodeIfPresent(originTitle, forKey: .originTitle)
            try c.encodeIfPresent(originURL, forKey: .originURL)
            try c.encodeIfPresent(confidence, forKey: .confidence)
            try c.encodeIfPresent(reason, forKey: .reason)
            try c.encodeIfPresent(agentID, forKey: .agentID)
            try c.encodeIfPresent(agentNote, forKey: .agentNote)
        }
    }

    /// POST /v1/desk/<id>/start: start it where proposed, or in `place` instead, on `agent`
    /// and `model` (and `effort`, or an open model on the PC) when given. With `continueChat`,
    /// nothing new starts: the request goes to that session as its next message (queued if
    /// it's working), and the reply is that session; the agent and model given switch it first
    /// (its agent only between replies, else 409). Older services ignore the new fields.
    struct DeskStartRequest: Codable {
        var place: DeskPlace? = nil
        var agent: String? = nil
        var model: String? = nil
        var effort: String? = nil
        var openModel: String? = nil
        var continueChat: UUID? = nil
        /// Continuing a thread that already carries another open task: that task goes back to
        /// To do (else 409).
        var replace: Bool? = nil
        /// A new name for the task, given as it starts: the task and its new thread take it.
        var title: String? = nil
    }

    /// GET /v1/desk/<id>/threads?place=<id or "loose"> (socket: action "threads", with `place`):
    /// sessions already in that place that look like the same work, best first. Continuing
    /// one sends the request there instead of starting a new session. With all=1 (socket:
    /// `all` true), every open thread there, best matches first: Link a thread's choices.
    struct DeskThread: Codable, Identifiable, Hashable {
        /// The session.
        var id: UUID
        /// Its own title.
        var title: String
        /// What it last said or was asked, short.
        var detail: String? = nil
        /// Its agent and model: "Claude · Opus 5.5 · Medium".
        var settings: String? = nil
        var updatedAt: Date
        var isRunning: Bool
        /// "clear": very likely the same work, chosen unless you pick otherwise; "possible":
        /// it shares some of the request's words; "other" (asked for with all=1): it doesn't.
        var match: String
        /// The open task it already carries; linking this request to it sends that one back to To do.
        var task: String? = nil
    }

    /// POST /v1/desk/silence (socket: action "silence"): takes one waiting thing off the Desk,
    /// on every device, without answering it. The DeskWaiting's chatID, id and text: a new
    /// approval, plan or questions, or a newer reply that asks something, shows again.
    /// POST /v1/desk/unsilence (socket: action "unsilence"), the same body: puts a silenced
    /// thing (one of the Desk's `silenced`) back on the Desk. Answers the Desk; something
    /// not silenced is left as it is. A service older than it answers 404.
    struct DeskSilenceRequest: Codable {
        var chatID: UUID
        var id: UUID
        var text: String? = nil
    }

    // MARK: - Automations

    /// A project's routine (GET /v1/automations): the Mac keeps one automation per weekday,
    /// and those that share a project, name, instructions, time and agent show as one.
    struct AutomationRoutine: Codable, Identifiable, Hashable {
        /// Its first day's automation; any of `ids` names the routine in the routes.
        var id: UUID
        var ids: [UUID]
        var title: String
        var instructions: String
        /// The project's name, and its folder.
        var project: String
        /// Empty for General, retained as a string so older phone clients can still read the list.
        var projectFolder: String
        var reportSessionID: UUID? = nil
        var reportSessionTitle: String? = nil
        /// Desk Agent that owns this routine, if any.
        var agentID: UUID? = nil
        var agentName: String? = nil
        /// "claude" or "codex": who does each run.
        var agent: String
        /// The model's name and the effort; nil: the agent's defaults.
        var model: String? = nil
        var effort: String? = nil
        /// The weekdays it runs on, 1 Sunday to 7 Saturday.
        var days: [Int]
        var hour: Int
        var minute: Int
        /// On for any of its days.
        var enabled: Bool
        /// Days switched off on the Mac while others are on; nil when all match.
        var pausedDays: [Int]? = nil
        var lastRunAt: Date? = nil
        /// The last run's session, while it's still there.
        var lastThreadID: UUID? = nil
        /// What the last run says last, as the session list shows it.
        var lastResult: String? = nil
        /// The last run is still working.
        var isRunning: Bool? = nil
        var nextRunAt: Date? = nil
    }

    /// POST /v1/automations/<id>: changes every day of the routine; leave the rest nil. New
    /// days copy the routine, and days left out are deleted.
    struct AutomationEdit: Codable {
        var title: String? = nil
        var instructions: String? = nil
        var days: [Int]? = nil
        var hour: Int? = nil
        var minute: Int? = nil
        var enabled: Bool? = nil
        /// "claude" or "codex"; another agent starts on its default model and effort.
        var agent: String? = nil
    }

    /// Pin to Top on the Mac, or not.
    struct PinRequest: Codable {
        var pinned: Bool
    }

    /// The accounts' usage, as the Mac sees it: each agent's limit windows (from its latest
    /// report) and the account each is signed in to.
    struct Usage: Codable {
        struct Window: Codable, Hashable {
            var label: String
            /// 0 to 1: how much of the limit is used.
            var fraction: Double?
            var resetsAt: Date?
            /// A limit's burn rate (share per hour), when it would run out at that pace, and
            /// whether that's before it resets. Absent from older Macs.
            var perHour: Double? = nil
            var runsOutAt: Date? = nil
            var runsOutBeforeReset: Bool? = nil
        }
        var claude: [Window]
        var codex: [Window]
        /// Gemini's limits (agy); nil from a Mac without Gemini.
        var gemini: [Window]? = nil
        /// Active signed-in direct Claude account email and plan (e.g. "Max 20x").
        var claudeAccount: String? = nil
        var claudePlan: String? = nil
        /// The Google account Gemini (agy) is signed in to; nil when unknown or from older Macs.
        var geminiAccount: String? = nil
        /// Whether Codex is signed in to ChatGPT; nil from older Macs.
        var codexSignedIn: Bool? = nil
    }

    /// Saved secret metadata (values stay in the Mac's Keychain and are never sent to the phone).
    struct SecretItem: Codable, Identifiable, Hashable {
        var id: UUID
        var name: String
        var variable: String
        var note: String
        var username: String
        var projects: [String]
        var studios: [UUID]
        var hasValue: Bool
        var created: Date

        var isAccount: Bool { !username.isEmpty }
        var isEverywhere: Bool { projects.isEmpty && studios.isEmpty }

        /// Letters, digits, and underscores, starting with a letter.
        static func variableName(from text: String) -> String {
            let cleaned = text.uppercased()
                .replacingOccurrences(of: "[^A-Z0-9]+", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            return cleaned.first?.isLetter == true ? cleaned : (cleaned.isEmpty ? "" : "SECRET_" + cleaned)
        }

        static func isValidVariable(_ text: String) -> Bool {
            text.range(of: "^[A-Z][A-Z0-9_]*$", options: .regularExpression) != nil
        }
    }

    /// GET /v1/secrets (and the reply after saving/removing): metadata plus available scope targets.
    struct SecretsResponse: Codable {
        struct ProjectOption: Codable, Identifiable, Hashable {
            var name: String
            var folder: String
            var id: String { folder }
        }
        struct StudioOption: Codable, Identifiable, Hashable {
            var id: UUID
            var name: String
        }
        var secrets: [SecretItem]
        var projects: [ProjectOption]
        var studios: [StudioOption]
    }

    /// POST /v1/secrets: adds a secret (id == nil) or edits one (nil/empty value keeps the saved one).
    struct SecretSaveRequest: Codable {
        var id: UUID? = nil
        var name: String
        var variable: String
        var note: String = ""
        var username: String = ""
        var value: String? = nil
        var projects: [String] = []
        var studios: [UUID] = []
    }

    /// Sets the session's Brief; empty clears it.
    struct BriefRequest: Codable {
        var brief: String
    }

    struct EditItemRequest: Codable {
        var text: String
    }

    struct AutoResumeRequest: Codable {
        var enabled: Bool
    }

    struct QueuedSelectAllRequest: Codable {
        var selected: Bool
    }

    struct QueuedReorderRequest: Codable {
        var itemIDs: [UUID]
    }

    /// Nonblocking questions have no pending approval or request to resolve.
    enum AsyncQuestionState: String, Codable, Hashable {
        case open, sending, uncertain, answered, dismissed, ended

        var acceptsInput: Bool { self == .open || self == .ended }
        var label: String {
            switch self {
            case .open: "Optional question"
            case .sending: "Sending answer…"
            case .uncertain: "Delivery unconfirmed"
            case .answered: "Answered"
            case .dismissed: "Dismissed"
            case .ended: "Turn ended · Follow up"
            }
        }

        static func message(_ questions: [(String, String)], answers: [String: [String]]) -> String {
            questions.compactMap { id, title -> String? in
                guard let values = answers[id], !values.isEmpty else { return nil }
                return "Question: " + title + "\nAnswer: " + values.joined(separator: ", ")
            }.joined(separator: "\n\n")
        }
    }

    struct Item: Codable, Identifiable, Hashable {
        enum Kind: String, Codable { case user, assistant, thought, tool, plan, notice, approval, image, questions, shell }
        var id: UUID
        var kind: Kind
        var text: String
        /// An agent's reply still being written.
        var isStreaming: Bool
        /// Narration mid-task rather than the reply.
        var isCommentary: Bool
        /// For tool rows: running, done, or failed.
        var toolState: String?
        /// Waiting for an answer on the Mac (approvals and question cards).
        var isPending: Bool
        var attachments: [File]
        /// Queued while the agent works, not yet picked up.
        var isQueued: Bool
        /// Armed to auto-send as soon as the active turn finishes.
        var sendNext: Bool? = nil
        /// Approval rows: the decision asked for, and what was decided.
        var approval: Approval? = nil
        /// Question rows: what the agent asked, and the answers once sent.
        var questions: [Question]? = nil
        var asyncQuestionState: AsyncQuestionState? = nil
        var answers: [String: [String]]? = nil
        /// Approval detail (the command, or the plan) and `!` command output.
        var detail: String? = nil
        /// A plan's steps.
        var planSteps: [PlanStep]? = nil
        /// On a reply that ended a turn: how long the turn took.
        var workedSeconds: Int? = nil
    }

    struct PlanStep: Codable, Hashable {
        var step: String
        /// "pending", "in_progress", or "completed".
        var status: String
    }

    /// A subagent or background command still running apart from the reply.
    struct BackgroundTask: Codable, Hashable, Identifiable {
        var id: String
        /// "agent" or "shell".
        var kind: String
        var title: String
        var detail: String?
        var startedAt: Date
    }

    struct Approval: Codable, Hashable {
        /// A plan to start building, rather than a single action to allow.
        var isPlan: Bool
        /// "pending", "approved", "approvedForSession", "denied", or "expired".
        var state: String
        /// An Agent scope-change approval (mandatory single Allow / Deny).
        var isScope: Bool? = nil
        /// False when "Allow for Session" is disallowed (e.g. scope-change approvals).
        var allowForSession: Bool? = nil
    }

    struct Question: Codable, Hashable, Identifiable {
        struct Option: Codable, Hashable {
            var label: String
            var detail: String
        }
        var id: String
        var header: String
        var question: String
        var options: [Option]
        var multiSelect: Bool
        var isSecret: Bool
    }

    /// Allow or deny an action, or start building a plan.
    struct DecisionRequest: Codable {
        /// "approved", "approvedForSession", or "denied".
        var decision: String
    }

    /// Answers by question id; nil skips the questions.
    struct AnswersRequest: Codable {
        var answers: [String: [String]]?
    }

    struct File: Codable, Identifiable, Hashable {
        var id: UUID
        var name: String
        var mediaType: String
        var isImage: Bool
        /// PDFs and images: modification time and size, to refresh a changed saved copy.
        var revision: String? = nil
        var byteCount: Int64? = nil
        /// Still image dimensions in pixels (orientation-adjusted), so placeholders match exact aspect ratio.
        var width: Int? = nil
        var height: Int? = nil
    }

    /// POST /v1/chats/<id>/files/batch: fetches multiple display-sized files in one HTTP round-trip.
    struct BatchFilesRequest: Codable {
        struct Entry: Codable, Hashable {
            var id: UUID
            var max: Int? = nil
        }
        var items: [Entry]
    }

    struct SendRequest: Codable {
        var text: String
        /// Images sent with the message, such as a sketch (PNG or JPEG).
        var images: [Upload]? = nil
        /// Stop the agent and send this right away ("Send Now"), rather than adding it to
        /// the reply in progress.
        var now: Bool? = nil
        /// Add directly to the waiting queue without starting a turn (even if idle).
        var queue: Bool? = nil
        /// When adding to the queue while working, arm this message to auto-send once the turn finishes.
        var sendNext: Bool? = nil

        /// Base64 already expands originals by a third. Escaping its slashes again can
        /// push an otherwise valid upload beyond the companion request limit.
        func encodedForUpload() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            return try encoder.encode(self)
        }
    }

    struct Upload: Codable {
        var name: String
        var data: Data
    }

    /// Requests can carry images or videos, so allow this much.
    static let maxRequestBytes = 80_000_000

    struct Unchanged: Codable {
        var unchanged = true
        var revision: Int
    }

    struct ErrorResponse: Codable {
        var error: String
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static let encoder: JSONEncoder = makeEncoder()
    static let decoder: JSONDecoder = makeDecoder()
}

extension Companion.SettingsRequest {
    /// Choices made before something starts (New Chat, the Desk's start step), one change at a
    /// time: switching agent or preset starts that part over; the rest add up. `backend` is
    /// the agent the options shown are for.
    mutating func add(_ change: Companion.SettingsRequest, backend: String?) {
        if let preset = change.preset {
            self = .init(preset: preset)
        } else if let picked = change.backend, picked != backend {
            // Drop the previous agent's settings, but keep the entire Quick Switch choice.
            self = .init(backend: picked, model: change.model, effort: change.effort)
        } else if let open = change.openModel {
            openModel = open; bedrockModel = nil; effort = nil
        } else if let bedrock = change.bedrockModel {
            bedrockModel = bedrock; openModel = nil; effort = nil
        } else {
            if let model = change.model { self.model = model; effort = nil; openModel = nil; bedrockModel = nil }
            if let effort = change.effort { self.effort = effort }
            if let mode = change.mode { self.mode = mode }
            if let fast = change.fastMode { fastMode = fast }
        }
    }

    /// Nothing chosen yet.
    var isEmpty: Bool { backend == nil && model == nil && effort == nil && mode == nil && preset == nil && fastMode == nil && openModel == nil && bedrockModel == nil }
}

extension Companion.ChatOptions {
    /// The model in use: an open model, Bedrock model, or the agent's own.
    var currentModel: Companion.ModelOption? {
        if let bedrock = bedrockModel { return bedrockModels?.first { $0.id == bedrock } }
        return openModel == nil ? models(for: backend).first { $0.id == model } : nil
    }

    /// One agent's model list.
    func models(for backend: String) -> [Companion.ModelOption] {
        switch backend {
        case "codex": codexModels
        case "gemini": geminiModels ?? []
        case "bedrock": bedrockModels ?? []
        default: claudeModels
        }
    }

    /// Runs on the same agent, model and effort.
    func sameModel(as other: Companion.ChatOptions) -> Bool {
        backend == other.backend && model == other.model && effort == other.effort && openModel == other.openModel && bedrockModel == other.bedrockModel
    }
}

extension Companion.ChatList {
    /// A pressure reading the phone can't read is dropped, never the whole list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(Int.self, forKey: .revision)
        groups = try c.decode([Companion.ChatGroup].self, forKey: .groups)
        pins = try c.decodeIfPresent([Companion.Pin].self, forKey: .pins)
        activity = try c.decodeIfPresent([Companion.TurnCompletion].self, forKey: .activity)
        pressure = try? c.decodeIfPresent(Companion.Pressure.self, forKey: .pressure)
        viewIcons = try? c.decodeIfPresent([String: String].self, forKey: .viewIcons)
        modelColors = try? c.decodeIfPresent(Companion.ModelColors.self, forKey: .modelColors)
        if modelColors?.isValid == false { modelColors = nil }
    }
}

extension Companion {
    struct BrowserTab: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var title: String
        var url: String

        var displayTitle: String {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            if let host = URL(string: url)?.host, !host.isEmpty { return host }
            return url.isEmpty ? "New Tab" : url
        }
    }

    struct BrowserSite: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var name: String
        var url: String
    }

    struct SavedBrowserTab: Codable, Identifiable, Equatable, Hashable, Sendable {
        var url: String
        var title: String

        var id: String { url }

        var displayTitle: String {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            if let host = URL(string: url)?.host, !host.isEmpty { return host }
            return url.isEmpty ? "Saved Tab" : url
        }
    }

    struct BrowserTabGroup: Codable, Identifiable, Equatable, Hashable, Sendable {
        var id: String
        var name: String
        var color: String
        var sessionID: String? = nil
        var collapsed: Bool = false
        var activeTabID: String? = nil
        var tabIDs: [String] = []
        var savedTabs: [SavedBrowserTab] = []
        var updatedAt: Double? = nil

        static let palette = ["blue", "purple", "teal", "orange", "pink", "green", "amber", "indigo"]

        static func defaultColor(for seed: String) -> String {
            var hash: UInt64 = 14695981039346656037
            for byte in seed.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1099511628211
            }
            return palette[Int(hash % UInt64(palette.count))]
        }

        var isRestorable: Bool { tabIDs.isEmpty && !savedTabs.isEmpty }
    }

    struct BrowserPendingLogin: Codable, Equatable, Identifiable, Sendable {
        var id: UUID
        var host: String
        var originURL: String
        var loginURL: String
        var username: String
        var suggestedName: String
        var suggestedVariable: String
        var suggestedNote: String
        var existingSecretID: UUID? = nil
        var existingSecretName: String? = nil
        var existingSecretVariable: String? = nil

        var isUpdate: Bool { existingSecretID != nil }
    }

    struct BrowserSaveSecretRequest: Codable, Sendable {
        var captureID: UUID
        var name: String
        var variable: String
        var username: String
        var note: String
        var projects: [String] = []
        var studios: [UUID] = []
        var updateSecretID: UUID? = nil
        var saveSite: Bool = true
    }

    struct BrowserDismissSecretRequest: Codable, Sendable {
        var captureID: UUID? = nil
        var neverForSite: Bool = false
    }

    struct BrowserStatus: Codable, Equatable, Sendable {
        var isRunning: Bool
        var mode: String
        var tabs: [BrowserTab]
        var selectedTabID: String?
        var currentURL: String
        var currentTitle: String
        var canGoBack: Bool
        var canGoForward: Bool
        var viewportWidth: Int
        var viewportHeight: Int
        var isMobileViewport: Bool? = nil
        var savedSites: [BrowserSite]
        var frameSeq: Int
        var groups: [BrowserTabGroup]? = nil
        var pendingLogin: BrowserPendingLogin? = nil
    }

    struct BrowserViewportRequest: Codable, Sendable {
        var width: Int
        var height: Int
        var mobile: Bool
        var deviceScaleFactor: Double? = nil
        var reloadIfModeChanged: Bool? = nil
    }

    struct BrowserStartRequest: Codable, Sendable {
        var url: String? = nil
        var chatID: String? = nil
    }

    struct BrowserActionRequest: Codable, Sendable {
        var kind: String
        var tabID: String? = nil
        var url: String? = nil
        var x: Double? = nil
        var y: Double? = nil
        var deltaX: Double? = nil
        var deltaY: Double? = nil
        var clickCount: Int? = nil
        var button: String? = nil
        var text: String? = nil
        var key: String? = nil
        var code: String? = nil
        var vk: Int? = nil
        var modifiers: Int? = nil
        var commands: [String]? = nil
        var groupID: String? = nil
        var sessionID: String? = nil
        var name: String? = nil
        var color: String? = nil
        var collapsed: Bool? = nil
    }

    struct BrowserActionResponse: Codable, Sendable {
        var ok: Bool
        var text: String? = nil
        var status: BrowserStatus? = nil
    }
}

#if os(macOS)
/// File-backed store for Agent Browser tab groups (`tab-groups.json`), shared between the Mac app,
/// the Companion daemon bridge, and `bin/agent-browser` (with `session-tabs.json` mirrored for
/// backward compatibility).
struct BrowserTabGroupStore {
    struct FilePayload: Codable {
        var version: Int = 1
        var groups: [Companion.BrowserTabGroup] = []
    }

    struct LiveTab {
        var id: String
        var title: String
        var url: String
    }

    let browserRoot: URL
    var groupsFileURL: URL { browserRoot.appendingPathComponent("tab-groups.json") }
    var sessionTabsFileURL: URL { browserRoot.appendingPathComponent("session-tabs.json") }

    static func isBlankURL(_ url: String) -> Bool {
        let lower = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "about:blank" || lower.hasPrefix("chrome://newtab")
    }

    func loadGroups() -> [Companion.BrowserTabGroup] {
        var groups: [Companion.BrowserTabGroup] = []
        if let data = try? Data(contentsOf: groupsFileURL),
           let payload = try? JSONDecoder().decode(FilePayload.self, from: data) {
            groups = payload.groups
        }
        // Import any legacy session-tabs.json bindings not yet represented in tab-groups.json.
        if let legacyData = try? Data(contentsOf: sessionTabsFileURL),
           let legacy = try? JSONDecoder().decode([String: String].self, from: legacyData) {
            let claimed = Set(groups.flatMap(\.tabIDs))
            for (sid, tid) in legacy where !sid.isEmpty && !tid.isEmpty {
                let sidLower = sid.lowercased()
                if let idx = groups.firstIndex(where: { $0.sessionID?.lowercased() == sidLower }) {
                    if !groups[idx].tabIDs.contains(tid), !claimed.contains(tid) {
                        groups[idx].tabIDs.append(tid)
                        if groups[idx].activeTabID == nil { groups[idx].activeTabID = tid }
                    }
                } else if !claimed.contains(tid) {
                    groups.append(Companion.BrowserTabGroup(
                        id: sid,
                        name: "Session",
                        color: Companion.BrowserTabGroup.defaultColor(for: sid),
                        sessionID: sid,
                        collapsed: false,
                        activeTabID: tid,
                        tabIDs: [tid],
                        savedTabs: [],
                        updatedAt: Date().timeIntervalSince1970
                    ))
                }
            }
        }
        return groups
    }

    func saveGroups(_ groups: [Companion.BrowserTabGroup]) {
        try? FileManager.default.createDirectory(at: browserRoot, withIntermediateDirectories: true)
        let payload = FilePayload(version: 1, groups: groups)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload) {
            let tmp = browserRoot.appendingPathComponent("tab-groups.json.tmp.\(UUID().uuidString)")
            if (try? data.write(to: tmp, options: .atomic)) != nil {
                _ = try? FileManager.default.replaceItemAt(groupsFileURL, withItemAt: tmp)
                try? FileManager.default.removeItem(at: tmp)
            }
        }
        // Mirror primary live tab per session into legacy session-tabs.json.
        var legacy: [String: String] = [:]
        for g in groups {
            guard let sid = g.sessionID, !sid.isEmpty else { continue }
            if let primary = (g.activeTabID.flatMap { g.tabIDs.contains($0) ? $0 : nil }) ?? g.tabIDs.first {
                legacy[sid] = primary
            }
        }
        if let ldata = try? JSONEncoder().encode(legacy) {
            let tmp = browserRoot.appendingPathComponent("session-tabs.json.tmp.\(UUID().uuidString)")
            if (try? ldata.write(to: tmp, options: .atomic)) != nil {
                _ = try? FileManager.default.replaceItemAt(sessionTabsFileURL, withItemAt: tmp)
                try? FileManager.default.removeItem(at: tmp)
            }
        }
    }

    /// Reconciles stored groups against live Chrome tabs: prunes dead tab IDs, updates saved URLs
    /// for groups with live tabs, and preserves saved URLs for groups whose Chrome tabs vanished
    /// across a restart so they can be restored on demand.
    func reconcile(liveTabs: [LiveTab], sessionTitleLookup: ((UUID) -> String?)? = nil) -> [Companion.BrowserTabGroup] {
        var groups = loadGroups()
        let liveByID = Dictionary(uniqueKeysWithValues: liveTabs.map { ($0.id, $0) })
        var seenLive: Set<String> = []
        var changed = false

        for i in groups.indices {
            let before = groups[i]
            let filtered = groups[i].tabIDs.filter { id in
                guard liveByID[id] != nil, !seenLive.contains(id) else { return false }
                seenLive.insert(id)
                return true
            }
            groups[i].tabIDs = filtered
            if let active = groups[i].activeTabID, !filtered.contains(active) {
                groups[i].activeTabID = filtered.first
            } else if groups[i].activeTabID == nil {
                groups[i].activeTabID = filtered.first
            }

            if !filtered.isEmpty {
                let snapshots: [Companion.SavedBrowserTab] = filtered.compactMap { id in
                    guard let tab = liveByID[id], !Self.isBlankURL(tab.url) else { return nil }
                    return Companion.SavedBrowserTab(url: tab.url, title: tab.title)
                }
                if !snapshots.isEmpty {
                    groups[i].savedTabs = snapshots
                }
            }
            // Refresh default placeholder names ("Session") from live session titles when available.
            if let sidStr = groups[i].sessionID, let sid = UUID(uuidString: sidStr),
               let lookup = sessionTitleLookup, let title = lookup(sid)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty,
               (groups[i].name.isEmpty || groups[i].name == "Session") {
                groups[i].name = title
            }
            if groups[i] != before { changed = true }
        }

        // Drop session groups that have neither live tabs nor saved URLs to restore.
        let countBefore = groups.count
        groups.removeAll { $0.tabIDs.isEmpty && $0.savedTabs.isEmpty && $0.sessionID != nil }
        if groups.count != countBefore { changed = true }

        if changed { saveGroups(groups) }
        return groups
    }

    func groupForSession(_ sessionID: String, in groups: [Companion.BrowserTabGroup]? = nil) -> Companion.BrowserTabGroup? {
        let list = groups ?? loadGroups()
        let lower = sessionID.lowercased()
        return list.first { $0.sessionID?.lowercased() == lower }
    }

    func primaryTabID(forSession sessionID: String, liveIDs: Set<String>) -> String? {
        guard let g = groupForSession(sessionID) else { return nil }
        if let active = g.activeTabID, liveIDs.contains(active) { return active }
        return g.tabIDs.first { liveIDs.contains($0) }
    }

    @discardableResult
    func createGroup(name: String, color: String? = nil, sessionID: String? = nil, initialTab: LiveTab? = nil) -> Companion.BrowserTabGroup {
        var groups = loadGroups()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Tab Group" : trimmed
        let id = sessionID ?? UUID().uuidString

        // If linking to a session that already owns a group, reuse that group.
        if let sid = sessionID, !sid.isEmpty {
            let lower = sid.lowercased()
            if let idx = groups.firstIndex(where: { $0.sessionID?.lowercased() == lower }) {
                if !trimmed.isEmpty { groups[idx].name = trimmed }
                if let color, !color.isEmpty { groups[idx].color = color }
                if let tab = initialTab {
                    removeTabFromAll(tab.id, in: &groups)
                    groups[idx].tabIDs.append(tab.id)
                    groups[idx].activeTabID = tab.id
                    if !Self.isBlankURL(tab.url), !groups[idx].savedTabs.contains(where: { $0.url == tab.url }) {
                        groups[idx].savedTabs.append(.init(url: tab.url, title: tab.title))
                    }
                }
                groups[idx].collapsed = false
                groups[idx].updatedAt = Date().timeIntervalSince1970
                saveGroups(groups)
                return groups[idx]
            }
        }

        if let tab = initialTab {
            removeTabFromAll(tab.id, in: &groups)
        }
        let saved: [Companion.SavedBrowserTab] = {
            guard let tab = initialTab, !Self.isBlankURL(tab.url) else { return [] }
            return [.init(url: tab.url, title: tab.title)]
        }()
        let group = Companion.BrowserTabGroup(
            id: id,
            name: finalName,
            color: (color?.isEmpty == false ? color! : Companion.BrowserTabGroup.defaultColor(for: id)),
            sessionID: sessionID,
            collapsed: false,
            activeTabID: initialTab?.id,
            tabIDs: initialTab.map { [$0.id] } ?? [],
            savedTabs: saved,
            updatedAt: Date().timeIntervalSince1970
        )
        groups.append(group)
        saveGroups(groups)
        return group
    }

    func assignTab(_ tab: LiveTab, toGroup groupID: String?) -> [Companion.BrowserTabGroup] {
        var groups = loadGroups()
        removeTabFromAll(tab.id, in: &groups)
        if let groupID, let idx = groups.firstIndex(where: { $0.id == groupID }) {
            if !groups[idx].tabIDs.contains(tab.id) {
                groups[idx].tabIDs.append(tab.id)
            }
            groups[idx].activeTabID = tab.id
            groups[idx].collapsed = false
            if !Self.isBlankURL(tab.url), !groups[idx].savedTabs.contains(where: { $0.url == tab.url }) {
                groups[idx].savedTabs.append(.init(url: tab.url, title: tab.title))
            }
            groups[idx].updatedAt = Date().timeIntervalSince1970
        }
        saveGroups(groups)
        return groups
    }

    func recordTabClosed(_ tabID: String, url: String?) -> [Companion.BrowserTabGroup] {
        var groups = loadGroups()
        for i in groups.indices {
            if groups[i].tabIDs.contains(tabID) {
                groups[i].tabIDs.removeAll { $0 == tabID }
                if groups[i].activeTabID == tabID {
                    groups[i].activeTabID = groups[i].tabIDs.first
                }
                if let url, !url.isEmpty {
                    groups[i].savedTabs.removeAll { $0.url == url }
                }
                groups[i].updatedAt = Date().timeIntervalSince1970
            }
        }
        groups.removeAll { $0.tabIDs.isEmpty && $0.savedTabs.isEmpty && $0.sessionID != nil }
        saveGroups(groups)
        return groups
    }

    func setActiveTab(_ tabID: String) {
        var groups = loadGroups()
        var changed = false
        for i in groups.indices where groups[i].tabIDs.contains(tabID) {
            if groups[i].activeTabID != tabID {
                groups[i].activeTabID = tabID
                changed = true
            }
        }
        if changed { saveGroups(groups) }
    }

    func renameGroup(_ groupID: String, to name: String) -> [Companion.BrowserTabGroup] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return loadGroups() }
        var groups = loadGroups()
        if let idx = groups.firstIndex(where: { $0.id == groupID }) {
            groups[idx].name = trimmed
            groups[idx].updatedAt = Date().timeIntervalSince1970
            saveGroups(groups)
        }
        return groups
    }

    func setColor(_ color: String, forGroup groupID: String) -> [Companion.BrowserTabGroup] {
        var groups = loadGroups()
        if let idx = groups.firstIndex(where: { $0.id == groupID }) {
            groups[idx].color = color
            groups[idx].updatedAt = Date().timeIntervalSince1970
            saveGroups(groups)
        }
        return groups
    }

    func setCollapsed(_ collapsed: Bool, forGroup groupID: String) -> [Companion.BrowserTabGroup] {
        var groups = loadGroups()
        if let idx = groups.firstIndex(where: { $0.id == groupID }) {
            groups[idx].collapsed = collapsed
            saveGroups(groups)
        }
        return groups
    }

    func linkGroup(_ groupID: String, toSession sessionID: String?, sessionTitle: String? = nil) -> [Companion.BrowserTabGroup] {
        var groups = loadGroups()
        if let sid = sessionID, !sid.isEmpty {
            let lower = sid.lowercased()
            // Detach any other group previously linked to this session so each session links cleanly to one group.
            for i in groups.indices where groups[i].id != groupID && groups[i].sessionID?.lowercased() == lower {
                groups[i].sessionID = nil
            }
        }
        if let idx = groups.firstIndex(where: { $0.id == groupID }) {
            groups[idx].sessionID = sessionID
            if let title = sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty,
               (groups[idx].name.isEmpty || groups[idx].name == "Tab Group" || groups[idx].name == "Session") {
                groups[idx].name = title
            }
            groups[idx].updatedAt = Date().timeIntervalSince1970
            saveGroups(groups)
        }
        return groups
    }

    func ungroup(_ groupID: String) -> [Companion.BrowserTabGroup] {
        var groups = loadGroups()
        groups.removeAll { $0.id == groupID }
        saveGroups(groups)
        return groups
    }

    /// Removes the group and returns its live tab IDs so the caller can close them in Chrome.
    func removeGroupForClosing(_ groupID: String) -> (tabIDs: [String], groups: [Companion.BrowserTabGroup]) {
        var groups = loadGroups()
        let tabIDs = groups.first(where: { $0.id == groupID })?.tabIDs ?? []
        groups.removeAll { $0.id == groupID }
        saveGroups(groups)
        return (tabIDs, groups)
    }

    func markRestored(groupID: String, createdTabs: [LiveTab]) -> [Companion.BrowserTabGroup] {
        var groups = loadGroups()
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return groups }
        for tab in createdTabs {
            removeTabFromAll(tab.id, in: &groups)
        }
        groups[idx].tabIDs = createdTabs.map(\.id)
        groups[idx].activeTabID = createdTabs.first?.id
        groups[idx].collapsed = false
        let saved = createdTabs.filter { !Self.isBlankURL($0.url) }.map { Companion.SavedBrowserTab(url: $0.url, title: $0.title) }
        if !saved.isEmpty { groups[idx].savedTabs = saved }
        groups[idx].updatedAt = Date().timeIntervalSince1970
        saveGroups(groups)
        return groups
    }

    private func removeTabFromAll(_ tabID: String, in groups: inout [Companion.BrowserTabGroup]) {
        for i in groups.indices where groups[i].tabIDs.contains(tabID) {
            groups[i].tabIDs.removeAll { $0 == tabID }
            if groups[i].activeTabID == tabID {
                groups[i].activeTabID = groups[i].tabIDs.first
            }
        }
    }
}

/// Shared login detection, naming, secret matching, and `sites.json` helpers for Agent Browser
/// (used by both the Mac `AgentBrowserClient` and the daemon `DaemonBrowserBridge`).
///
/// Security invariants:
/// - Captured passwords stay strictly in process memory until saved to Keychain or cleared.
/// - Never logged, written to disk outside Keychain, or sent over HTTP/socket responses.
enum BrowserCredentialHelper {
    static let bindingName = "__chatterboxCredentialCapture"
    static let neverSaveHostsDefaultsKey = "agentBrowserNeverSaveHosts"

    struct CapturedEvent: Decodable {
        var kind: String
        var url: String?
        var host: String?
        var title: String?
        var username: String?
        var password: String?
    }

    struct StagedCapture: Equatable {
        var id: UUID = UUID()
        var host: String
        var originURL: String
        var loginURL: String
        var pageTitle: String
        var username: String
        var password: String
        var capturedAt: Date = Date()
    }

    struct SecretSummary: Equatable {
        var id: UUID
        var name: String
        var variable: String
        var username: String
        var note: String
    }

    /// Idempotent JS injected via `Page.addScriptToEvaluateOnNewDocument` and `Runtime.evaluate`.
    /// Observes `<form>` submits, Enter-key submits, login button clicks, and `pagehide` while
    /// filtering out 2FA/OTP/CVV fields and mismatched password-confirmation pairs.
    static let captureScript: String = #"""
    (function() {
      if (window.__chatterboxCredObserverInstalled) return;
      window.__chatterboxCredObserverInstalled = true;

      var OTP_RE = /\b(otp|totp|2fa|mfa|passcode|verif(y|ication)|auth.?code|security.?code|sms.?code|one.?time|pin|cvv|cvc|ssn)\b/i;
      var USER_RE = /(user|email|e-mail|login|account|identifier|handle|member|phone|uid|uname)/i;
      var SKIP_BTN_RE = /\b(show|hide|reveal|toggle|eye|forgot|reset|cancel|back|clear|close|privacy|terms|help)\b/i;
      var lastUsername = "";

      function send(payload) {
        try {
          if (typeof window.__chatterboxCredentialCapture === "function") {
            window.__chatterboxCredentialCapture(JSON.stringify(payload));
          }
        } catch (_) {}
      }

      function isVisible(el) {
        if (!el || el.disabled) return false;
        var type = (el.type || "").toLowerCase();
        if (type === "hidden") return false;
        try {
          var style = window.getComputedStyle(el);
          if (!style || style.display === "none" || style.visibility === "hidden") return false;
          var r = el.getBoundingClientRect();
          return r.width > 0 || r.height > 0;
        } catch (_) {
          return true;
        }
      }

      function fieldMeta(el) {
        return [
          el.name || "",
          el.id || "",
          el.placeholder || "",
          el.getAttribute("aria-label") || "",
          el.getAttribute("autocomplete") || ""
        ].join(" ");
      }

      function isOTPOrCardField(el) {
        var ac = (el.getAttribute("autocomplete") || "").toLowerCase();
        if (ac === "one-time-code" || ac.indexOf("cc-") !== -1) return true;
        var meta = fieldMeta(el);
        if (OTP_RE.test(meta)) return true;
        var maxLen = parseInt(el.getAttribute("maxlength") || "0", 10);
        var im = (el.getAttribute("inputmode") || "").toLowerCase();
        if (maxLen > 0 && maxLen <= 6 && (im === "numeric" || im === "decimal")) return true;
        return false;
      }

      function collectInputs(root) {
        var out = [];
        function walk(node) {
          if (!node || !node.querySelectorAll) return;
          var list = node.querySelectorAll("input");
          for (var i = 0; i < list.length; i++) out.push(list[i]);
          var all = node.querySelectorAll("*");
          for (var j = 0; j < all.length; j++) {
            if (all[j].shadowRoot) walk(all[j].shadowRoot);
          }
        }
        walk(root || document);
        return out;
      }

      function isUsernameCandidate(el) {
        if (!isVisible(el) || isOTPOrCardField(el)) return false;
        var type = (el.type || "text").toLowerCase();
        if (type === "password" || type === "checkbox" || type === "radio" || type === "submit" || type === "button" || type === "file" || type === "search" || type === "number") {
          return false;
        }
        var ac = (el.getAttribute("autocomplete") || "").toLowerCase();
        if (ac.indexOf("username") !== -1 || ac.indexOf("email") !== -1) return true;
        if (type === "email") return true;
        if (type === "text" || type === "tel" || type === "") {
          return USER_RE.test(fieldMeta(el));
        }
        return false;
      }

      function findUsername(scope, passwordInput) {
        var inputs = collectInputs(scope || document);
        var preferred = "";
        var fallbackBeforePw = "";
        var seenPw = false;
        for (var i = 0; i < inputs.length; i++) {
          var el = inputs[i];
          if (el === passwordInput) {
            seenPw = true;
            continue;
          }
          var val = (el.value || "").trim();
          if (!val || val.length > 256) continue;
          if (isUsernameCandidate(el)) {
            preferred = val;
            if (!seenPw) break;
          } else if (!seenPw && isVisible(el) && !isOTPOrCardField(el)) {
            var type = (el.type || "text").toLowerCase();
            if (type === "text" || type === "email" || type === "tel") {
              fallbackBeforePw = val;
            }
          }
        }
        return preferred || fallbackBeforePw || lastUsername || "";
      }

      function extractPassword(scope) {
        var inputs = collectInputs(scope || document);
        var pws = [];
        for (var i = 0; i < inputs.length; i++) {
          var el = inputs[i];
          if ((el.type || "").toLowerCase() !== "password") continue;
          if (!isVisible(el) || isOTPOrCardField(el)) continue;
          var val = el.value || "";
          if (val.length >= 4) pws.push({ el: el, val: val });
        }
        if (pws.length === 0) return null;
        if (pws.length === 1) return pws[0];
        if (pws.length === 2) {
          // Signup or reset form with confirmation field: only capture when they match.
          return pws[0].val === pws[1].val ? pws[0] : null;
        }
        // Change-password form (current + new + confirm): capture the new password when confirmed.
        var last = pws[pws.length - 1];
        var prev = pws[pws.length - 2];
        if (last.val === prev.val) return last;
        return null;
      }

      function pageInfo() {
        var title = document.title || "";
        try {
          if (window.top && window.top.document && window.top.document.title) {
            title = window.top.document.title;
          }
        } catch (_) {}
        return {
          url: window.location.href || "",
          host: window.location.hostname || "",
          title: title
        };
      }

      function emitUsername(val) {
        var trimmed = (val || "").trim();
        if (!trimmed || trimmed.length > 256) return;
        lastUsername = trimmed;
        var info = pageInfo();
        if (!info.host) return;
        send({
          kind: "username",
          url: info.url,
          host: info.host,
          title: info.title,
          username: trimmed
        });
      }

      function emitSubmit(scope) {
        var info = pageInfo();
        if (!info.host) return;
        var found = extractPassword(scope) || (scope ? extractPassword(document) : null);
        if (!found) {
          // Still capture username on step 1 of multi-step logins (email -> Next -> password).
          var u = findUsername(scope || document, null);
          if (u) emitUsername(u);
          return;
        }
        var username = findUsername(scope || found.el.form || document, found.el);
        if (username) lastUsername = username;
        send({
          kind: "submit",
          url: info.url,
          host: info.host,
          title: info.title,
          username: username,
          password: found.val
        });
      }

      document.addEventListener("change", function(e) {
        var t = e.target;
        if (t && t.tagName === "INPUT" && isUsernameCandidate(t) && t.value) {
          emitUsername(t.value);
        }
      }, true);

      document.addEventListener("submit", function(e) {
        emitSubmit(e.target && e.target.tagName === "FORM" ? e.target : document);
      }, true);

      document.addEventListener("keydown", function(e) {
        if (e.key !== "Enter") return;
        var t = e.target;
        if (!t) return;
        if (t.tagName === "INPUT") {
          if ((t.type || "").toLowerCase() === "password") {
            emitSubmit(t.form || document);
          } else if (isUsernameCandidate(t) && t.value) {
            emitUsername(t.value);
            if (t.form) emitSubmit(t.form);
          } else if (t.form) {
            emitSubmit(t.form);
          }
        }
      }, true);

      document.addEventListener("click", function(e) {
        var el = e.target;
        if (!el || !el.closest) return;
        var btn = el.closest("button, input[type='submit'], input[type='button'], [role='button']");
        if (!btn) return;
        var label = [
          btn.innerText || "",
          btn.value || "",
          btn.getAttribute("aria-label") || "",
          btn.getAttribute("title") || ""
        ].join(" ").trim();
        if (SKIP_BTN_RE.test(label)) return;
        emitSubmit(btn.form || btn.closest("form") || document);
      }, true);

      window.addEventListener("pagehide", function() { emitSubmit(document); }, true);
      window.addEventListener("beforeunload", function() { emitSubmit(document); }, true);
    })();
    """#

    private static let authSubdomains: Set<String> = [
        "www", "app", "auth", "login", "signin", "sign-in", "sso", "id",
        "account", "accounts", "my", "portal", "dashboard", "admin",
        "console", "web", "m", "mobile", "secure", "oauth", "identity", "cloud",
    ]

    private static let secondLevelTLDs: Set<String> = [
        "co", "com", "org", "net", "gov", "edu", "ac",
    ]

    private static let knownBrands: [String: String] = [
        "stripe": "Stripe",
        "clickup": "ClickUp",
        "reviewstudio": "ReviewStudio",
        "github": "GitHub",
        "gitlab": "GitLab",
        "microsoftonline": "Microsoft",
        "microsoft": "Microsoft",
        "live": "Microsoft",
        "office": "Microsoft",
        "google": "Google",
        "apple": "Apple",
        "icloud": "iCloud",
        "usarchery": "USA Archery",
        "wordpress": "WordPress",
        "cloudflare": "Cloudflare",
        "openai": "OpenAI",
        "anthropic": "Anthropic",
        "amazon": "Amazon",
        "aws": "AWS",
        "paypal": "PayPal",
        "hubspot": "HubSpot",
        "dropbox": "Dropbox",
        "figma": "Figma",
        "slack": "Slack",
        "linear": "Linear",
        "notion": "Notion",
        "vercel": "Vercel",
        "shopify": "Shopify",
        "canva": "Canva",
        "adobe": "Adobe",
        "atlassian": "Atlassian",
        "okta": "Okta",
        "auth0": "Auth0",
        "zoom": "Zoom",
        "salesforce": "Salesforce",
        "mailchimp": "Mailchimp",
        "squarespace": "Squarespace",
        "sport80": "Sport:80",
    ]

    static func normalizeHost(_ rawHost: String) -> String {
        var h = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if h.hasPrefix("www.") { h = String(h.dropFirst(4)) }
        return h
    }

    static func originURL(from urlString: String) -> String {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return urlString
        }
        if let port = url.port,
           !((scheme == "https" && port == 443) || (scheme == "http" && port == 80)) {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// Extracts the primary brand slug from a hostname (e.g. `dashboard.stripe.com` -> `"stripe"`).
    static func siteSlug(forHost rawHost: String) -> String {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return "" }
        let parts = host.split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return host }
        // Drop TLD (and second-level TLD like `.co.uk` when present).
        var end = parts.count - 1
        if end >= 2, parts[parts.count - 1].count == 2, secondLevelTLDs.contains(parts[end - 1]) {
            end -= 1
        }
        let stem = Array(parts[0..<end])
        let candidate = stem.last(where: { !authSubdomains.contains($0) }) ?? stem.last ?? parts[0]
        return candidate.lowercased()
    }

    static func suggestedSiteName(host rawHost: String, pageTitle: String = "") -> String {
        let slug = siteSlug(forHost: rawHost)
        if let brand = knownBrands[slug] { return brand }
        if !slug.isEmpty {
            let words = slug.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { part -> String in
                let s = String(part)
                return s.prefix(1).uppercased() + s.dropFirst()
            }
            let joined = words.joined(separator: " ")
            if !joined.isEmpty { return joined }
        }
        let trimmedTitle = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            for sep in [" | ", " - ", " — ", " · "] {
                if let piece = trimmedTitle.components(separatedBy: sep).first,
                   !piece.trimmingCharacters(in: .whitespaces).isEmpty {
                    return piece.trimmingCharacters(in: .whitespaces)
                }
            }
            return trimmedTitle
        }
        return normalizeHost(rawHost)
    }

    /// Mirrors `SecretEntry.variableName(from:)` without coupling `CompanionAPI` to `Secrets.swift`.
    static func variableName(from text: String) -> String {
        let cleaned = text.uppercased()
            .replacingOccurrences(of: "[^A-Z0-9]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return cleaned.first?.isLetter == true ? cleaned : (cleaned.isEmpty ? "" : "SECRET_" + cleaned)
    }

    static func suggestedVariable(name: String, existingVariables: Set<String>) -> String {
        let base = variableName(from: name)
        let root = base.isEmpty ? "SITE_LOGIN" : base
        if !existingVariables.contains(root) { return root }
        var n = 2
        while existingVariables.contains("\(root)_\(n)") { n += 1 }
        return "\(root)_\(n)"
    }

    static func siteSecretVariable(forHost rawHost: String, sitesFileURL: URL) -> String? {
        let targetHost = normalizeHost(rawHost)
        let targetSlug = siteSlug(forHost: targetHost)
        guard !targetHost.isEmpty,
              let data = try? Data(contentsOf: sitesFileURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
            return nil
        }
        // First pass: exact normalized host match on url or loginUrl.
        for (_, rec) in dict {
            guard let secret = (rec["secret"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !secret.isEmpty else { continue }
            for key in ["loginUrl", "url"] {
                if let urlStr = rec[key] as? String,
                   let h = URL(string: urlStr)?.host,
                   normalizeHost(h) == targetHost {
                    return secret
                }
            }
        }
        // Second pass: same root domain slug (e.g. `auth.example.com` vs `app.example.com`).
        if !targetSlug.isEmpty {
            for (_, rec) in dict {
                guard let secret = (rec["secret"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !secret.isEmpty else { continue }
                for key in ["loginUrl", "url"] {
                    if let urlStr = rec[key] as? String,
                       let h = URL(string: urlStr)?.host,
                       siteSlug(forHost: h) == targetSlug {
                        return secret
                    }
                }
            }
        }
        return nil
    }

    /// Finds an existing Chatterbox Secret that represents this site + account, if any.
    static func findMatchingSecret(
        host rawHost: String,
        username rawUsername: String,
        entries: [SecretSummary],
        sitesFileURL: URL
    ) -> SecretSummary? {
        let host = normalizeHost(rawHost)
        let slug = siteSlug(forHost: host)
        let username = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. Direct match via `sites.json` `secret` variable.
        if let mappedVar = siteSecretVariable(forHost: host, sitesFileURL: sitesFileURL),
           let entry = entries.first(where: { $0.variable.caseInsensitiveCompare(mappedVar) == .orderedSame }) {
            let entryUser = entry.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if username.isEmpty || entryUser.isEmpty || entryUser == username {
                return entry
            }
        }

        // 2. Match by username + host/brand hint in note, name, or variable.
        func entryMatchesSite(_ e: SecretSummary) -> Bool {
            let hay = [e.name, e.variable, e.note].joined(separator: " ").lowercased()
            if !host.isEmpty && hay.contains(host) { return true }
            if slug.count >= 3 && hay.contains(slug) { return true }
            if let brand = knownBrands[slug]?.lowercased(), hay.contains(brand) { return true }
            return false
        }

        if !username.isEmpty {
            if let exact = entries.first(where: {
                $0.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == username && entryMatchesSite($0)
            }) {
                return exact
            }
        }

        // 3. Fallback when username wasn't captured: match an account whose note explicitly mentions this host.
        if username.isEmpty, !host.isEmpty {
            if let byHost = entries.first(where: { $0.note.lowercased().contains(host) }) {
                return byHost
            }
        }
        return nil
    }

    static func buildPendingLogin(
        from capture: StagedCapture,
        entries: [SecretSummary],
        sitesFileURL: URL,
        matchesSavedValue: (UUID, String) -> Bool
    ) -> Companion.BrowserPendingLogin? {
        let existing = findMatchingSecret(
            host: capture.host,
            username: capture.username,
            entries: entries,
            sitesFileURL: sitesFileURL
        )
        // Already saved with the exact same password — don't bother the user.
        if let existing, matchesSavedValue(existing.id, capture.password) {
            return nil
        }

        let siteName = suggestedSiteName(host: capture.host, pageTitle: capture.pageTitle)
        let usedVars = Set(entries.map(\.variable))
        let suggestedVar = existing?.variable ?? suggestedVariable(name: siteName, existingVariables: usedVars)
        let origin = capture.originURL.isEmpty ? originURL(from: capture.loginURL) : capture.originURL
        let note = existing?.note.isEmpty == false
            ? (existing?.note ?? "")
            : "Login for \(origin)"

        return Companion.BrowserPendingLogin(
            id: capture.id,
            host: normalizeHost(capture.host),
            originURL: origin,
            loginURL: capture.loginURL,
            username: capture.username.isEmpty ? (existing?.username ?? "") : capture.username,
            suggestedName: existing?.name ?? siteName,
            suggestedVariable: suggestedVar,
            suggestedNote: note,
            existingSecretID: existing?.id,
            existingSecretName: existing?.name,
            existingSecretVariable: existing?.variable
        )
    }

    /// Saves or updates an entry in `AgentBrowser/sites.json` while preserving any custom fields
    /// (such as `totpSecret` or CSS selectors) already configured for that site.
    @discardableResult
    static func upsertSavedSite(
        name: String,
        originURL: String,
        loginURL: String,
        secretVariable: String,
        sitesFileURL: URL
    ) throws -> String {
        var root: [String: [String: Any]] = [:]
        if let data = try? Data(contentsOf: sitesFileURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            root = existing
        }

        let targetHost = normalizeHost(URL(string: loginURL)?.host ?? URL(string: originURL)?.host ?? "")
        let targetSlug = siteSlug(forHost: targetHost)

        let matchedKey: String? = root.first(where: { _, rec in
            for field in ["loginUrl", "url"] {
                if let u = rec[field] as? String, let h = URL(string: u)?.host {
                    let nh = normalizeHost(h)
                    if !targetHost.isEmpty && (nh == targetHost || (!targetSlug.isEmpty && siteSlug(forHost: nh) == targetSlug)) {
                        return true
                    }
                }
            }
            if let s = rec["secret"] as? String, s.caseInsensitiveCompare(secretVariable) == .orderedSame {
                return true
            }
            return false
        })?.key

        let siteID: String = {
            if let matchedKey { return matchedKey }
            let raw = (targetSlug.isEmpty ? name : targetSlug)
                .lowercased()
                .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            let base = raw.isEmpty ? "site" : raw
            if root[base] == nil { return base }
            var n = 2
            while root["\(base)-\(n)"] != nil { n += 1 }
            return "\(base)-\(n)"
        }()

        var record = root[siteID] ?? [:]
        record["name"] = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if (record["url"] as? String ?? "").isEmpty {
            record["url"] = originURL.isEmpty ? loginURL : originURL
        }
        if !loginURL.isEmpty {
            record["loginUrl"] = loginURL
        }
        record["secret"] = secretVariable
        root[siteID] = record

        try FileManager.default.createDirectory(at: sitesFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: sitesFileURL, options: .atomic)
        return siteID
    }

    static func neverSaveHosts(defaults: UserDefaults = .standard) -> Set<String> {
        let list = defaults.stringArray(forKey: neverSaveHostsDefaultsKey) ?? []
        return Set(list.map(normalizeHost).filter { !$0.isEmpty })
    }

    static func isNeverSaveHost(_ rawHost: String, defaults: UserDefaults = .standard) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return false }
        return neverSaveHosts(defaults: defaults).contains(host)
    }

    static func addNeverSaveHost(_ rawHost: String, defaults: UserDefaults = .standard) {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return }
        var set = neverSaveHosts(defaults: defaults)
        set.insert(host)
        defaults.set(Array(set).sorted(), forKey: neverSaveHostsDefaultsKey)
    }
}
#endif

/// A thread family's card (a session with its Sidechats and work threads inside), on the Mac
/// and the phone, in list and card view: most recent first, at most `collapsedLimit` shown until
/// it's expanded ("Show N more"). One that needs you or is working is always among the shown.
enum ThreadFamilyLimit {
    static let collapsedLimit = 3

    static func visible<Child>(_ children: [Child], expanded: Bool, updatedAt: (Child) -> Date,
                               isActive: (Child) -> Bool) -> (shown: [Child], hidden: Int) {
        let ordered = children.enumerated().sorted { a, b in
            let x = updatedAt(a.element), y = updatedAt(b.element)
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
        guard !expanded, ordered.count > collapsedLimit else { return (ordered, 0) }
        let active = ordered.indices.filter { isActive(ordered[$0]) }
        var keep = Set(active)
        for index in ordered.indices where keep.count < collapsedLimit { keep.insert(index) }
        let shown = ordered.indices.filter(keep.contains).map { ordered[$0] }
        return (shown, ordered.count - shown.count)
    }
}

/// The browser service owns these preferences and the recovery history for both clients.
struct BrowserLibrary: Codable {
    struct Options: Codable, Equatable {
        var automatic = false
        var idleDays = 3
        var closeArchived = true
        var savedDays = 30
        var recoveryDays = 7
    }

    struct Row: Codable, Identifiable, Equatable {
        var id: String
        var title: String
        var url: String
        var group: String?
        var groupID: String?
        var pinned = false
        var protectedBy: String?
        var reasons: [String] = []
        var saved: [Companion.SavedBrowserTab]? = nil
        var lastUsed: Double
        var isCandidate: Bool { !pinned && protectedBy == nil && !reasons.isEmpty }
        func matches(_ query: String) -> Bool {
            let parts = [title, url, group ?? ""] + (saved ?? []).flatMap { [$0.title, $0.url] }
            return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
                parts.contains { $0.localizedStandardContains(String(word)) }
            }
        }
    }

    struct Request: Codable {
        enum Action: String, Codable { case list, pin, unpin, cleanup, recover, configure, close, closeGroup }
        var action: Action
        var id: String? = nil
        var targets: [Row]? = nil
        var options: Options? = nil
        var current: String? = nil
    }
    var rows: [Row] = []
    var recentlyClosed: [Row] = []
    var options = Options()
    var opened: String?
    var message: String?
}

#if canImport(SwiftUI) && !CHATTERBOX_HEADLESS
import SwiftUI

extension Companion.DeskCardStatus {
    /// Color palette matching `DeskStatusBadge` in `DeskUpdateTooltip.swift`.
    var color: Color {
        switch self {
        case .needsYou: .orange
        case .working: .purple
        case .ready: .teal
        case .waiting: .indigo
        case .todo: .blue
        }
    }
}
#endif
