import Foundation

/// The Codex backend. Codex runs its own agent loop and keeps the history, so this
/// side only starts turns, steers and interrupts them, answers approval requests,
/// and maps Codex's item events onto the same transcript rows Claude uses.
extension ChatSession {
    private var server: CodexAppServer { codexServer }
    /// The app-server on the machine this chat runs on.
    var codexServer: CodexAppServer { .server(for: record.runOn) }

    /// Where Codex works: the chat's folder, or its workspace on the PC.
    private func codexFolder(_ settings: CodexSettings) -> String {
        runMachine.map(pcWorkspace(on:)) ?? settings.folder
    }

    /// Execution cwd passed to Codex: local Planning Sidechats execute in their own writable
    /// Sidechat folder so macOS Seatbelt keeps the parent project folder read-only while allowing
    /// plans, mockups, /tmp, and network access freely.
    func codexExecutionFolder(_ settings: CodexSettings) -> String {
        if record.isReadOnlySidechat, let sidechat = ensureSidechatWorkspace() {
            return sidechat.path
        }
        return codexFolder(settings)
    }

    /// An open model replaces Codex's own; its effort is limited to what Ollama accepts.
    private func codexTurnModel(_ settings: CodexSettings) -> (model: String?, effort: String?) {
        if let open = record.openModel { return (open, Self.openModelEffort(settings.effort)) }
        return (settings.model, settings.effort)
    }

    /// A per-thread override leaves Codex defaults, other models and local providers alone.
    private func codexContextWindow(_ settings: CodexSettings) -> Int? {
        record.openModel == nil && settings.model == "gpt-6.3-astra" ? 872_000 : nil
    }

    // MARK: - Settings

    func setCodexFolder(_ path: String) {
        if let remoteCommand {remoteCommand("settings",["codexFolder":.string(path)]);return}
        record.codex?.folder = path
        onChange?(self)
    }

    func setCodexModel(_ model: String?) {
        if let remoteCommand {remoteCommand("settings",["codexModel":model.map(JSON.string) ?? .null]);return}
        guard model != record.codex?.model else { return }
        record.codex?.model = model
        record.codex?.effort = nil
        noteSettingsChange()
        onChange?(self)
    }

    func setCodexEffort(_ effort: String?) {
        if let remoteCommand {remoteCommand("settings",["codexEffort":effort.map(JSON.string) ?? .null]);return}
        guard effort != record.codex?.effort else { return }
        record.codex?.effort = effort
        noteSettingsChange()
        onChange?(self)
    }

    // MARK: - Turns

    func setCodexFastMode(_ enabled: Bool) {
        if let remoteCommand {remoteCommand("settings",["fastMode":.bool(enabled)]);return}
        guard record.codex != nil, record.codex?.fastMode != enabled else { return }
        record.codex?.fastMode = enabled
        noteSettingsChange()
        onChange?(self)
    }

    func codexSend(_ message: UserMessage) {
        if isRunning {
            // Codex supports steering natively: the text joins the running turn.
            let item = appendUserItem(message, steered: true)
            onChange?(self)
            if let turn = codexTurnID {
                Task { await codexSteer(message, turn: turn, item: item) }
            } else {
                pendingSteering.append(message)
                pendingSteeringItems.append(item)
            }
            return
        }
        setTitleIfNeeded(message)
        appendUserItem(message)
        // Shown before the turn starts, which can take a moment.
        onChange?(self)
        beginCodexTurn(message)
    }

    /// Starts any restored queued Codex messages once a reattached turn has already ended.
    func startQueuedCodexIfIdle() {
        guard !isRunning, !isRestartingThread, !pendingSteering.isEmpty else { return }
        let queued = UserMessage(text: pendingSteering.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n"),
                                 attachments: pendingSteering.flatMap(\.attachments))
        let queuedItems = pendingSteeringItems
        pendingSteering.removeAll()
        pendingSteeringItems.removeAll()
        guard !queued.text.isEmpty || !queued.attachments.isEmpty else {
            queuedItems.forEach(markPickedUp)
            return
        }
        onChange?(self)
        beginCodexTurn(queued, items: queuedItems)
    }

    /// `items` are queued rows this turn delivers, e.g. messages that missed the last turn.
    private func beginCodexTurn(_ message: UserMessage, items: [UUID] = []) {
        isRunning = true
        codexTurnID = nil
        codexStopRequested = false
        codexTurnMessageItems = []
        codexStartInFlight = true
        onChange?(self)
        Task { await codexStartTurn(message, items: items) }
    }

    func codexInterrupt() {
        codexStopRequested = true
        guard let thread = record.codex?.threadId, let turn = codexTurnID else {
            if !codexStartInFlight {
                Task {
                    do {
                        _ = try await codexReconcileMissingTurn()
                        if isRunning, codexTurnID != nil { codexInterrupt() }
                    } catch { notice("Couldn't stop: \(error.localizedDescription)") }
                }
            }
            return
        }
        Task { try? await server.request("turn/interrupt", ["threadId": .string(thread), "turnId": .string(turn)]) }
    }

    /// Codex's process is shared. Stop this turn and explicitly resume the same thread;
    /// do not terminate the server, archive it, or fall back to a different conversation.
    func codexRestartThread() async throws {
        guard let settings = record.codex else { throw CodexError(message: "This session isn't set up for Codex.") }
        let deadline = Date().addingTimeInterval(10)
        if isRunning, codexTurnID == nil, !codexStartInFlight {
            _ = try await codexReconcileMissingTurn()
        }
        while isRunning, codexTurnID == nil {
            guard Date() < deadline else { throw CodexError(message: "The current turn hasn't connected yet. Try Stop, then restart again.") }
            try await Task.sleep(for: .milliseconds(50))
        }
        if isRunning, let thread = record.codex?.threadId, let turn = codexTurnID {
            _ = try await server.request("turn/interrupt", ["threadId": .string(thread), "turnId": .string(turn)], timeout: .seconds(10))
            let stopDeadline = Date().addingTimeInterval(10)
            while isRunning {
                guard Date() < stopDeadline else { throw CodexError(message: "The current reply hasn't stopped. Reconnection was cancelled to avoid overlapping replies.") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        guard let thread = record.codex?.threadId else { return }
        codexRegisterHandler(thread)
        let skills = try await prepareCodexSkills()
        let configuration = codexConfigurationKey(for: settings)
        try await reloadIfConfigurationChanged(thread, skills: skills, configuration: configuration)
        var params = codexThreadParams(settings, skills: skills)
        params["threadId"] = .string(thread)
        params["excludeTurns"] = true
        let result = try await server.request("thread/resume", .object(params), timeout: .seconds(10))
        guard result["thread"]?["id"]?.string == thread else { throw CodexError(message: "Codex didn't reconnect to the original thread.") }
        lastAgentProfile = nil
        server.markLoaded(thread)
        codexLoadedSkills = skills
        codexLoadedConfiguration = configuration
    }

    /// A restored running flag may outlive its completed provider turn. Confirm the
    /// provider state before clearing it, and never resend queued user messages.
    @discardableResult
    func codexReconcileMissingTurn() async throws -> Bool {
        guard isRunning, codexTurnID == nil, !codexStartInFlight,
              let thread = record.codex?.threadId else { return false }
        let started = record.turnStartedAt
        var result = try await server.request("thread/read", ["threadId": .string(thread), "includeTurns": false], timeout: .seconds(10))
        guard isRunning, codexTurnID == nil, !codexStartInFlight,
              record.codex?.threadId == thread, record.turnStartedAt == started else { return false }
        if result["thread"]?["status"]?["type"]?.string == "idle" {
            codexStopRequested = false
            codexFinish(startQueued: false, preserveQueued: true)
            return true
        }
        // Only load turn history when the provider actually reports an active turn.
        result = try await server.request("thread/read", ["threadId": .string(thread), "includeTurns": true], timeout: .seconds(10))
        guard isRunning, codexTurnID == nil, !codexStartInFlight,
              record.codex?.threadId == thread, record.turnStartedAt == started else { return false }
        if let turn = result["thread"]?["turns"]?.array?.last(where: { $0["status"]?.string == "inProgress" }),
           let id = turn["id"]?.string {
            codexTurnID = id
            onChange?(self)
            return false
        }
        throw CodexError(message: "Codex couldn't confirm this thread's active turn. History and queued messages are kept.")
    }

    private func codexStartTurn(_ message: UserMessage, items: [UUID]) async {
        codexStartInFlight = true
        defer { codexStartInFlight = false }
        guard let settings = record.codex else { return }
        do {
            try await prepareOpenModel()
            // A PC chat's attachments are copied there first.
            let message = await uploadAttachments(Attachments.prepared(message, for: .codex), includingImages: true)
            try await preparePCWorkspace()
            // A resumed conversation can retain earlier tool denials even when its
            // developer instructions have changed. Refresh this guidance once on reconnect.
            let remindAgent = record.agentID != nil && record.automationID == nil &&
                record.sidechatOf == nil && record.workOf == nil && !isSidequest &&
                settings.threadId != nil && codexLoadedConfiguration == nil
            let thread = try await codexEnsureThread(settings)
            var input: [JSON] = []
            if remindAgent {
                input.append(Self.textInput("<app_note>\n\(Prompts.agentAvatarInstructions)\n</app_note>"))
            }
            if record.sentPersonality != record.personality {
                input.append(Self.textInput(Prompts.personalitySpec(record.personality)))
                record.sentPersonality = record.personality
            }
            if let shell = takeShellContext() { input.append(Self.textInput(shell)) }
            if let handoff = record.pendingHandoff {
                input.append(Self.textInput(handoff))
                record.pendingHandoff = nil
            }
            if (record.instructionsVersion ?? 1) < Prompts.instructionsVersion {
                input.append(Self.textInput(Prompts.instructionsUpdate(from: record.instructionsVersion ?? 1, workThreads: record.isInProject)))
                record.instructionsVersion = Prompts.instructionsVersion
            }
            let user = Prompts.userInstructions
            if user != (record.sentUserInstructions ?? "") {
                input.append(Self.textInput(Prompts.userInstructionsUpdate(user)))
                record.sentUserInstructions = user
            }
            if let studioUpdate = takeStudioInstructionsUpdate() { input.append(Self.textInput(studioUpdate)) }
            if let hubUpdate = takeHubContextUpdate() { input.append(Self.textInput(hubUpdate)) }
            if let status = takeSpaceStatusUpdate() { input.append(Self.textInput(status)) }
            if let tagsUpdate = takeContextTagsUpdate() { input.append(Self.textInput(tagsUpdate)) }
            if let profile = takeAgentProfileUpdate() { input.append(Self.textInput(profile)) }
            if let brief = takeBriefUpdate() { input.append(Self.textInput(brief)) }
            if let secrets = takeSecretsUpdate() { input.append(Self.textInput(secrets)) }
            if let computer = takeComputerUpdate() { input.append(Self.textInput(computer)) }
            if let route = takeCodexRouteUpdate() { input.append(Self.textInput(route)) }
            if let draftEdits = takeDraftEditsUpdate() { input.append(Self.textInput(draftEdits)) }
            input += inputs(for: message)

            var params: [String: JSON] = [
                "threadId": .string(thread),
                "input": .array(input),
                "cwd": .string(codexExecutionFolder(settings)),
                "approvalPolicy": approvalPolicy(settings),
                "approvalsReviewer": codexEffectiveModeID(settings) == "autoReview" ? "auto_review" : "user",
                "sandboxPolicy": sandboxPolicy(settings),
            ]
            let turnModel = codexTurnModel(settings)
            if let model = turnModel.model { params["model"] = .string(model) }
            if let effort = turnModel.effort { params["effort"] = .string(effort) }
            // Explicit standard resets any tier inherited by a resumed/forked thread.
            params["serviceTier"] = .string(settings.fastMode == true ? "fast" : "default")

            let result = try await server.request("turn/start", .object(params))
            items.forEach(markPickedUp)
            if isRunning, codexTurnID == nil { codexTurnID = result["turn"]?["id"]?.string }
            codexTurnDidGetID()
        } catch {
            lastAgentProfile = nil
            notice("Codex couldn't start: \(error.localizedDescription)")
            codexFinish(startQueued: false)
        }
    }

    private func prepareCodexSkills() async throws -> [JSON] {
        guard runMachine == nil else { return [] }
        let roots = try await server.prepareSkillRoots()
        let tools = record.openModel == nil ? ToolScopes.effective(for: self) : EffectiveTools()
        return Self.codexSkillConfig(tools, roots: roots)
    }

    /// Codex can ignore new skills and context limits on resume while a thread is loaded.
    /// This runs between turns and leaves other threads and the server alone.
    private func reloadIfConfigurationChanged(_ thread: String, skills: [JSON], configuration: String) async throws {
        await server.waitForThreadUnsubscribe(thread)
        guard server.isThreadSubscribed(thread),
              (codexLoadedSkills ?? []) != skills || codexLoadedConfiguration != configuration else { return }
        await server.unsubscribeIdleThread(thread)
        guard !server.isThreadSubscribed(thread) else {
            throw CodexError(message: "Codex is still busy. Try again once the thread can refresh its settings.")
        }
    }

    private func codexEnsureThread(_ settings: CodexSettings) async throws -> String {
        try await server.ensureStarted()
        let skills = try await prepareCodexSkills()

        let configuration = codexConfigurationKey(for: settings)

        if settings.threadId == nil { lastAgentProfile = nil }

        // A forked chat branches its source thread, keeping everything Codex knew.
        if settings.threadId == nil, let source = settings.forkFrom {
            record.codex?.forkFrom = nil
            do {
                var params = codexThreadParams(settings, skills: skills)
                params["threadId"] = .string(source)
                params["excludeTurns"] = true
                let result = try await server.request("thread/fork", .object(params))
                if let id = result["thread"]?["id"]?.string {
                    record.codex?.threadId = id
                    codexRegisterHandler(id)
                    server.markLoaded(id)
                    codexLoadedSkills = skills
                    codexLoadedConfiguration = configuration
                    onChange?(self)
                    return id
                }
            } catch {
                // Fall back to a new thread caught up on the conversation.
                let transcript = Self.transcript(record.items[...])
                if !transcript.isEmpty, record.pendingHandoff == nil {
                    record.pendingHandoff = Prompts.handoff(from: "", transcript: transcript, isWholeConversation: true,
                                                            toolsUsed: Self.toolsUsed(record.items[...]))
                }
            }
        }

        if let existing = settings.threadId {
            try await reloadIfConfigurationChanged(existing, skills: skills, configuration: configuration)
            codexRegisterHandler(existing)
            if server.isThreadSubscribed(existing), codexLoadedConfiguration == configuration { return existing }
            do {
                var params: [String: JSON] = [
                    "threadId": .string(existing), "cwd": .string(codexExecutionFolder(settings)), "excludeTurns": true,
                ]
                let threadParams = codexThreadParams(settings, skills: skills)
                params["model"] = threadParams["model"]
                params["config"] = threadParams["config"]
                // Existing Agent chats also need the current instructions for their scoped Desk commands.
                if record.isReadOnlySidechat || record.agentID != nil {
                    params["developerInstructions"] = threadParams["developerInstructions"]
                }
                lastAgentProfile = nil
                _ = try await server.request("thread/resume", .object(params))
                server.markLoaded(existing)
                codexLoadedSkills = skills
                codexLoadedConfiguration = configuration
                return existing
            } catch {
                notice("Couldn't reopen the earlier Codex session, so this continues in a new one.")
                record.codex?.threadId = nil
            }
        }

        let result = try await server.request("thread/start", .object(codexThreadParams(settings, skills: skills)))
        guard let id = result["thread"]?["id"]?.string else { throw CodexError(message: "Codex didn't return a thread.") }
        record.codex?.threadId = id
        record.sentPersonality = record.personality
        record.sentUserInstructions = Prompts.userInstructions
        record.sentStudioInstructions = studio?.noteKey(threadFolder: record.threadFolder) ?? ""
        record.sentHubKey = Hubs.noteKey(for: runMachine == nil ? Hubs.resolved(for: self) : Hubs.ResolvedContext(primary: nil, all: [], isHubRoot: false))
        record.sentTagsKey = ContextTags.noteKey(for: runMachine == nil ? ContextTags.resolvedTags(for: self) : [])
        record.sentBrief = record.brief ?? ""
        record.instructionsVersion = Prompts.instructionsVersion
        codexRegisterHandler(id)
        server.markLoaded(id)
        codexLoadedSkills = skills
        codexLoadedConfiguration = configuration
        onChange?(self)
        return id
    }

    /// Settings for a new (or forked) thread.
    private func codexThreadParams(_ settings: CodexSettings, skills: [JSON]) -> [String: JSON] {
        let resolvedHub = runMachine == nil ? Hubs.resolved(for: self) : Hubs.ResolvedContext(primary: nil, all: [], isHubRoot: false)
        let sidechatDir = ensureSidechatWorkspace()?.path
        let sandboxMode: String = if record.isReadOnlySidechat, sidechatDir != nil {
            "workspace-write"
        } else {
            ["readOnly": "read-only", "fullAccess": "danger-full-access"][codexEffectiveModeID(settings)] ?? "workspace-write"
        }
        var params: [String: JSON] = [
            "cwd": .string(codexExecutionFolder(settings)),
            "approvalPolicy": approvalPolicy(settings),
            "sandbox": .string(sandboxMode),
            "developerInstructions": .string(Prompts.fullInstructions(record.personality, backend: .codex, projectFolder: runMachine == nil ? record.boundFolder : nil,
                                                                         studio: studio, brief: record.brief, workThreads: record.isInProject, agentID: record.agentID,
                                                                         contextTags: runMachine == nil ? ContextTags.resolvedTags(for: self) : [],
                                                                         hubContext: resolvedHub, threadFolder: record.threadFolder,
                                                                         readOnlySidechat: record.isReadOnlySidechat,
                                                                         sidechatFolder: sidechatDir) + pcInstructions(workspace: codexFolder(settings))),
        ]
        if let model = codexTurnModel(settings).model { params["model"] = .string(model) }
        // Always explicit, so a thread that used another connection switches cleanly.
        params["config"] = .object(codexConnection.config)
        // The agent computer's tools, when this chat uses it.
        let computer = codexComputerConfig
        if !computer.isEmpty {
            var config = params["config"]?.object ?? [:]
            for (key, value) in computer { config[key] = value }
            params["config"] = .object(config)
        }
        // The Tools settings for this chat's levels: servers to add, what to turn off.
        // The Tools settings name Mac commands and folders, so a PC chat or open model goes without.
        let tools = runMachine != nil ? [:]
            : codexToolsConfig(record.openModel == nil ? ToolScopes.effective(for: self) : EffectiveTools(servers: sidechatServer.map { [$0] } ?? []),
                               codexServers: ToolDiscovery.codexServerNames(projectFolder: settings.folder), skillConfig: skills)
        if !tools.isEmpty {
            var config = params["config"]?.object ?? [:]
            for (key, value) in tools { config[key] = value }
            params["config"] = .object(config)
        }
        // Saved secrets in scope + this session's ID (for sidequest/tell/agent-browser/desk agents).
        var shellEnv = SecretVault.shared.environment(for: self)
        shellEnv["CHATTERBOX_CHAT_ID"] = id.uuidString
        if let agentID = record.agentID {
            shellEnv["CHATTERBOX_AGENT_ID"] = agentID.uuidString
            shellEnv["CHATTERBOX_AVATAR_KEY"] = avatarKey
            shellEnv["CHATTERBOX_ASSISTANT_ID"] = agentID.uuidString
        }
        var config = params["config"]?.object ?? [:]
        if let window = codexContextWindow(settings) {
            config["model_context_window"] = .number(Double(window))
        }
        config["shell_environment_policy.set"] = .object(shellEnv.mapValues { .string($0) })
        // Multi-directory mounting for Codex: Planning Sidechats stay strictly scoped to their own
        // writable Sidechat folder (with network access enabled), while regular threads keep
        // access to their Hub/Studio roots.
        if record.isReadOnlySidechat, let sidechatDir {
            config["sandbox_workspace_write.writable_roots"] = .array([.string(sidechatDir)])
            config["sandbox_workspace_write.network_access"] = .bool(true)
        } else {
            var extraRoots = Hubs.codexWritableRoots(for: resolvedHub)
            if record.threadFolder != nil, let sf = studio?.folder, !extraRoots.contains(sf) {
                extraRoots.append(sf)
            }
            if !extraRoots.isEmpty {
                config["sandbox_workspace_write.writable_roots"] = .array(extraRoots.map(JSON.string))
            }
        }
        params["config"] = .object(config)
        return params
    }

    /// A change to a thread-level setting needs a reload before the next turn.
    var codexConfigurationKey: String { codexConfigurationKey(for: record.codex) }

    private func codexConfigurationKey(for settings: CodexSettings?) -> String {
        let tools = ToolScopes.fingerprint(for: self)
        let secrets = "|secrets:" + SecretVault.shared.fingerprint(for: self) + (tools.isEmpty ? "" : "|tools:" + tools)
        let hubRoots = runMachine == nil ? Hubs.codexWritableRoots(for: Hubs.resolved(for: self)).joined(separator: ",") : ""
        let subRoot = runMachine == nil ? (record.threadFolder ?? "") : ""
        let hubKey = (hubRoots.isEmpty ? "" : "|hubRoots:" + hubRoots) + (subRoot.isEmpty ? "" : "|threadFolder:" + subRoot)
        let computer = computerConfigurationKey.isEmpty ? "" : "|" + computerConfigurationKey
        let window = settings.flatMap { codexContextWindow($0) }
        let windowKey = window.map { "|contextWindow:\($0)" } ?? ""
        let sidechatKey = record.isReadOnlySidechat && runMachine == nil ? "|sidechatPlanning:v2" : ""
        let agentKey = record.agentID.map { "|agent:" + $0.uuidString } ?? ""
        return codexConnection.key + secrets + hubKey + computer + windowKey + sidechatKey + agentKey
    }

    /// Routes the thread's events to this chat. After a relaunch, lines the saved transcript
    /// already reflects are skipped.
    func codexRegisterHandler(_ thread: String) {
        server.register(thread: thread) { [weak self] method, params, requestID in
            guard let self else { return }
            if let skipped = self.codexSkipProcess {
                if skipped == self.server.hostID, self.server.currentLineEnd <= self.codexSkipThrough { return }
                self.codexSkipProcess = nil
            }
            self.handleCodex(method: method, params: params, requestID: requestID)
            self.onStreamed?(self)
        }
    }

    private func codexSteer(_ message: UserMessage, turn: String, item: UUID) async {
        guard let thread = record.codex?.threadId else { return }
        do {
            var steerInput: [JSON] = []
            if let profile = takeAgentProfileUpdate() { steerInput.append(Self.textInput(profile)) }
            let draftEdits = record.pendingDraftEdits
            if let edits = draftEdits, !edits.isEmpty {
                steerInput.append(Self.textInput(Prompts.draftEditsUpdate(edits)))
            }
            steerInput += inputs(for: Attachments.prepared(message, for: .codex))
            _ = try await server.request("turn/steer", [
                "threadId": .string(thread), "input": .array(steerInput), "expectedTurnId": .string(turn),
            ])
            if draftEdits != nil { record.pendingDraftEdits = nil }
            markPickedUp(item)
        } catch {
            lastAgentProfile = nil
            // The turn most likely finished a moment ago; send the text as a new turn.
            if isRunning {
                pendingSteering.append(message)
                pendingSteeringItems.append(item)
            } else {
                beginCodexTurn(message, items: [item])
            }
        }
    }

    /// Images go to Codex as local images; other files are named by path so Codex can open them.
    /// A leading "/skill" becomes a skill input, which Codex loads before reading the text.
    func inputs(for message: UserMessage) -> [JSON] {
        var input: [JSON] = message.attachments.filter { $0.kind == .image }.map {
            ["type": "localImage", "path": .string($0.path)]
        }
        let files = message.attachments.filter { $0.kind != .image }
        var text = message.text
        if text.hasPrefix("/"), let (skill, rest) = SlashCommand.leading(text, in: codexSlashCommands), let path = skill.codexSkillPath {
            input.append(["type": "skill", "name": .string(skill.name), "path": .string(path)])
            text = rest.isEmpty ? "Use the \(skill.name) skill." : rest
        }
        if !files.isEmpty {
            let list = files.map { "- \($0.name): \($0.path)" }.joined(separator: "\n")
            text += (text.isEmpty ? "" : "\n\n") + "Attached files (read them from these paths):\n" + list
        }
        if !text.isEmpty { input.append(Self.textInput(text)) }
        return input
    }

    private func codexTurnDidGetID() {
        guard isRunning, let turn = codexTurnID else { return }
        onChange?(self)
        if codexStopRequested {
            codexInterrupt()
            return
        }
        let queued = zip(pendingSteering, pendingSteeringItems)
        pendingSteering.removeAll()
        pendingSteeringItems.removeAll()
        for (message, item) in queued { Task { await codexSteer(message, turn: turn, item: item) } }
    }

    private func codexFinish(startQueued: Bool, allowSendNext: Bool = false, preserveQueued: Bool = false) {
        record.items.removeAll {
            ($0.kind == .assistant || $0.kind == .thought) && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // Commands still running when the reply ends keep going in the background, watched
        // by their process in case Codex stopped them along with the reply.
        var carriedOn: Set<UUID> = []
        for (itemID, command) in codexRunningCommands {
            guard let row = codexItems[itemID], command.processID != nil else { continue }
            carriedOn.insert(row)
            addBackgroundTask(BackgroundTask(id: itemID, kind: .shell, title: command.command, detached: true,
                                             processID: command.processID, rowID: row))
        }
        codexRunningCommands = [:]
        for index in record.items.indices {
            if record.items[index].asyncQuestion?.state == .open {
                record.items[index].asyncQuestion?.state = .ended
            }
            if record.items[index].kind == .tool, record.items[index].toolState == .running,
               !carriedOn.contains(record.items[index].id) {
                record.items[index].toolState = .failed
            }
            if record.items[index].approvalState == .pending && !record.items[index].isChatterboxApproval {
                record.items[index].approvalState = .expired
            }
        }
        isRunning = false
        codexTurnID = nil
        codexStopRequested = false
        codexItems = [:]
        codexPlanItems = [:]
        record.updatedAt = Date()
        turnEnded()
        if !preserveQueued {
            pendingSteering.removeAll()
            pendingSteeringItems.removeAll()
        }
        onChange?(self)
        if startQueued, !isRestartingThread {
            dispatchPendingSendNowIfNeeded(allowSendNext: allowSendNext)
        } else {
            pendingSendNowIDs.removeAll()
        }
    }

    // MARK: - Events

    private func handleCodex(method: String, params: JSON, requestID: JSON?) {
        if let requestID {
            handleCodexRequest(method: method, params: params, id: requestID)
            return
        }
        switch method {
        case "turn/started":
            if isRunning, codexTurnID == nil {
                codexTurnID = params["turn"]?["id"]?.string
                codexTurnDidGetID()
            }

        case "item/started", "item/completed":
            if handleAsyncQuestionEvent(params) { return }
            if method == "item/started" { codexItemStarted(params["item"]) }
            else { codexItemCompleted(params["item"]) }

        case "item/agentMessage/delta":
            if let itemID = params["itemId"]?.string, let id = codexItems[itemID], let delta = params["delta"]?.string {
                updateItem(id) { if $0.asyncQuestion == nil { $0.text += delta } }
            }

        case "item/reasoning/summaryTextDelta":
            guard let itemID = params["itemId"]?.string, let delta = params["delta"]?.string else { break }
            let id = codexItems[itemID] ?? {
                let new = appendItem(DisplayItem(kind: .thought))
                codexItems[itemID] = new
                return new
            }()
            updateItem(id) { $0.text += delta }

        case "turn/plan/updated":
            let steps = (params["plan"]?.array ?? []).compactMap { step -> PlanStep? in
                guard let text = step["step"]?.string else { return nil }
                let status = step["status"]?.string == "inProgress" ? "in_progress" : (step["status"]?.string ?? "pending")
                return PlanStep(step: text, status: status)
            }
            let turn = params["turnId"]?.string ?? ""
            if let id = codexPlanItems[turn] {
                updateItem(id) { $0.planSteps = steps }
            } else if !steps.isEmpty {
                codexPlanItems[turn] = appendItem(DisplayItem(kind: .plan, planSteps: steps))
            }

        case "serverRequest/resolved":
            if let requestID = params["requestId"],
               let index = record.items.lastIndex(where: { $0.requestID == requestID && $0.approvalState == .pending }) {
                record.items[index].approvalState = .expired
            }

        case "error":
            if params["willRetry"] != .bool(true), let message = params["error"]?["message"]?.string {
                notice("Codex: \(message)")
            }

        case "turn/completed":
            codexTurnCompleted(params["turn"])

        case "thread/tokenUsage/updated":
            codexUpdateContext(params)

        case "chatterbox/processExited":
            clearBackgroundTasks()
            if isRunning {
                notice(params["message"]?.string ?? "Codex stopped unexpectedly.")
                codexFinish(startQueued: false)
            }

        default:
            break
        }
    }

    /// A request_user_input_async call is delivered as an agentMessage. The
    /// provider has already acknowledged the tool call and keeps working.
    func handleAsyncQuestionEvent(_ params: JSON) -> Bool {
        guard let item = params["item"], let key = item["id"]?.string, !key.isEmpty,
              let turn = params["turnId"]?.string, !turn.isEmpty,
              let thread = params["threadId"]?.string, thread == record.codex?.threadId else { return false }
        if item["type"]?.string == "userMessage", let client = item["clientId"]?.string,
           let id = UUID(uuidString: client) {
            confirmAsyncAnswer(id, thread: thread, turn: turn)
            return false
        }
        guard item["type"]?.string == "agentMessage" else { return false }
        let existing = codexItems[key]
        if let existing, record.items.last(where: { $0.id == existing })?.asyncQuestion != nil { return true }
        guard item["delivery"]?.string == "async", let raw = item["questions"]?.array, !raw.isEmpty else { return false }
        var questions: [AgentQuestion] = []
        for (index, entry) in raw.enumerated() {
            guard let title = entry["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return false }
            var seen = Set<String>()
            let options = (entry["options"]?.array ?? []).compactMap { value -> AgentQuestion.Option? in
                guard let label = value.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !label.isEmpty, seen.insert(label).inserted else { return nil }
                return .init(label: label, detail: "")
            }
            questions.append(.init(id: "\(key)-\(index)", header: "", question: title,
                                   options: options, multiSelect: false, isSecret: false))
        }
        if let saved = record.items.last(where: { $0.asyncQuestion?.callID == key && $0.asyncQuestion?.threadID == thread }) {
            // A replay can start with a plain placeholder before the structured completion.
            if let existing, existing != saved.id {
                record.items.removeAll { $0.id == existing && $0.kind == .assistant }
                codexTurnMessageItems.removeAll { $0 == existing }
            }
            codexItems[key] = saved.id
            return true
        }
        let live = isRunning && codexTurnID == turn
        var card = DisplayItem(kind: .questions, text: item["text"]?.string ?? questions.map(\.question).joined(separator: "\n"))
        card.asyncQuestion = .init(callID: key, threadID: thread, turnID: turn, state: live ? .open : .ended)
        card.questions = questions
        if let existing {
            // Some versions fill in the structured fields only on completion.
            card.id = existing
            updateItem(existing) { $0 = card }
            codexTurnMessageItems.removeAll { $0 == existing }
        } else {
            codexItems[key] = appendItem(card)
        }
        onChange?(self)
        return true
    }

    /// Claim the card synchronously on the service before the first suspension.
    /// Never use the ordinary steer fallback, which can enqueue a new turn.
    func answerAsyncQuestion(_ item: DisplayItem, question: DisplayItem.AsyncQuestion, answers: [String: [String]]?) {
        let id = item.id
        guard question.state.acceptsInput || question.state == .uncertain else { return }
        guard let answers else {
            updateItem(id) { $0.asyncQuestion?.state = .dismissed; $0.answers = nil }
            onChange?(self)
            return
        }
        if question.state == .uncertain {
            Task { await reconcileAsyncAnswer(id, question: question) }
            return
        }
        guard question.state == .open else { return }
        guard record.backend == .codex, record.codex?.threadId == question.threadID,
              isRunning, codexTurnID == question.turnID else {
            updateItem(id) { $0.asyncQuestion?.state = .ended }
            onChange?(self)
            return
        }
        let questions = item.questions ?? []
        var selected: [String: [String]] = [:]
        for q in questions {
            let values = (answers[q.id] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !values.isEmpty else { return }
            selected[q.id] = values
        }
        let text = Companion.AsyncQuestionState.message(questions.map { ($0.id, $0.question) }, answers: selected)
        guard !text.isEmpty else { return }
        updateItem(id) { $0.asyncQuestion?.state = .sending; $0.answers = selected }
        onChange?(self)
        let endpoint = server
        Task {
            // The turn can finish between the synchronous claim and this task.
            guard isRunning, codexTurnID == question.turnID, record.codex?.threadId == question.threadID,
                  record.backend == .codex else {
                updateItem(id) { $0.asyncQuestion?.state = .ended; $0.answers = nil }
                onChange?(self)
                return
            }
            do {
                let result = try await endpoint.request("turn/steer", [
                    "threadId": .string(question.threadID), "expectedTurnId": .string(question.turnID),
                    "clientUserMessageId": .string(id.uuidString), "input": .array([Self.textInput(text)])
                ], timeout: .seconds(25))
                if result["turnId"]?.string == question.turnID {
                    confirmAsyncAnswer(id, thread: question.threadID, turn: question.turnID)
                    return
                }
            } catch { /* The request may have been applied even if the reply was lost. */ }
            await reconcileAsyncAnswer(id, question: question)
        }
    }

    private func confirmAsyncAnswer(_ id: UUID, thread: String, turn: String) {
        guard let question = record.items.last(where: { $0.id == id })?.asyncQuestion,
              question.threadID == thread, question.turnID == turn,
              question.state == .sending || question.state == .uncertain else { return }
        updateItem(id) { $0.asyncQuestion?.state = .answered }
        onChange?(self)
    }

    /// An echoed client ID is proof of delivery. Missing history is not proof
    /// of failure, so a reconnect or another tap must never resend the answer.
    func reconcileAsyncAnswer(_ id: UUID, question: DisplayItem.AsyncQuestion) async {
        guard let current = record.items.last(where: { $0.id == id })?.asyncQuestion,
              current.state == .sending || current.state == .uncertain else { return }
        updateItem(id) { $0.asyncQuestion?.state = .uncertain }
        onChange?(self)
        guard record.codex?.threadId == question.threadID, record.backend == .codex,
              let result = try? await server.request("thread/turns/list", [
                "threadId": .string(question.threadID), "limit": 4, "itemsView": "full"
              ], timeout: .seconds(10)) else { return }
        let original = result["data"]?.array?.first { $0["id"]?.string == question.turnID }
        if original?["items"]?.array?.contains(where: {
            $0["type"]?.string == "userMessage" && $0["clientId"]?.string == id.uuidString
        }) == true {
            confirmAsyncAnswer(id, thread: question.threadID, turn: question.turnID)
        }
    }

    private static func contextChangePaths(_ item: JSON) -> [String] {
        (item["changes"]?.array ?? []).compactMap { change in
            guard change["kind"]?["type"]?.string != "delete" else { return nil }
            return change["kind"]?["move_path"]?.string ?? change["path"]?.string
        }
    }

    private func codexItemStarted(_ item: JSON?) {
        guard let item, let type = item["type"]?.string, let itemID = item["id"]?.string else { return }
        codexTrackHelpers(item)
        if type == "fileChange" {
            trackContextEdit("codex:" + itemID, paths: Self.contextChangePaths(item))
        }
        if type == "commandExecution" {
            trackContextEdit("codex:" + itemID, command: item["command"]?.string, cwd: item["cwd"]?.string)
            codexRunningCommands[itemID] = (Self.shortCommand(item["command"]?.string ?? ""),
                                            item["processId"]?.string.flatMap { Int32($0) })
        }
        switch type {
        case "agentMessage":
            let phase: DisplayItem.Phase = item["phase"]?.string == "commentary" ? .commentary : .streaming
            let id = appendItem(DisplayItem(kind: .assistant, text: item["text"]?.string ?? "", phase: phase))
            codexItems[itemID] = id
            codexTurnMessageItems.append(id)
        case "reasoning":
            if codexItems[itemID] == nil { codexItems[itemID] = appendItem(DisplayItem(kind: .thought)) }
        default:
            if let label = Self.label(for: item) {
                var row = DisplayItem(kind: .tool, text: label)
                row.tool = Self.toolKey(for: item)
                codexItems[itemID] = appendItem(row)
            }
        }
    }

    private func codexItemCompleted(_ item: JSON?) {
        guard let item, let type = item["type"]?.string, let itemID = item["id"]?.string else { return }
        codexTrackHelpers(item)
        codexRunningCommands[itemID] = nil
        if type == "commandExecution" || type == "fileChange" {
            let status = item["status"]?.string
            finishContextEdit("codex:" + itemID,
                success: (status == "completed" || status == nil) && (item["exitCode"]?.int ?? 0) == 0,
                paths: type == "fileChange" ? Self.contextChangePaths(item) : [])
        }
        // A background command from an earlier reply has ended.
        if let task = backgroundTasks.first(where: { $0.id == itemID }) {
            let failed = item["status"]?.string != "completed"
            if let row = task.rowID, let label = Self.label(for: item) { updateItem(row) { $0.text = label } }
            finishBackgroundTask(itemID, failed: failed)
            return
        }
        guard let id = codexItems[itemID] else {
            // A message can finish without a start event; show it anyway.
            if type == "agentMessage", let text = item["text"]?.string, !text.isEmpty {
                let phase: DisplayItem.Phase = item["phase"]?.string == "commentary" ? .commentary : .streaming
                let id = appendItem(DisplayItem(kind: .assistant, text: text, phase: phase))
                codexItems[itemID] = id
                codexTurnMessageItems.append(id)
            }
            if type == "imageGeneration", item["failure"].map({ $0 == .null }) ?? true { showGeneratedImage(item) }
            return
        }
        switch type {
        case "agentMessage":
            updateItem(id) {
                if let text = item["text"]?.string, !text.isEmpty { $0.text = text }
                switch item["phase"]?.string {
                case "commentary": $0.phase = .commentary
                case "final_answer": $0.phase = .final
                default: break
                }
            }
        case "reasoning":
            let summary = (item["summary"]?.array ?? []).compactMap(\.string).joined(separator: "\n\n")
            if !summary.isEmpty { updateItem(id) { $0.text = summary } }
        case "imageGeneration":
            let failed = item["failure"].map { $0 != .null } ?? false
            updateItem(id) { $0.toolState = failed ? .failed : .done }
            if !failed { showGeneratedImage(item) }
        case "fileChange":
            let status = item["status"]?.string
            updateItem(id) {
                if let label = Self.label(for: item) { $0.text = label }
                $0.toolState = (status == nil || status == "completed") ? .done : .failed
            }
            // Pages, pictures, and animations it wrote show in the reply, as with Claude.
            if status == nil || status == "completed" {
                for change in item["changes"]?.array ?? [] {
                    guard change["kind"]?["type"]?.string != "delete", let path = change["path"]?.string else { continue }
                    showWrittenFile(path)
                }
            }
        default:
            let status = item["status"]?.string
            updateItem(id) {
                if let label = Self.label(for: item) { $0.text = label }
                $0.toolState = (status == nil || status == "completed") ? .done : .failed
            }
        }
    }

    /// Copies a generated image into the attachment store and shows it in the chat.
    /// Codex saves it to disk (`savedPath`) and also returns it inline (`result`, base64).
    private func showGeneratedImage(_ item: JSON) {
        var attachment: Attachment?
        if let path = item["savedPath"]?.string, FileManager.default.fileExists(atPath: path) {
            attachment = try? Attachments.importFile(URL(fileURLWithPath: path))
        }
        if attachment == nil, let base64 = item["result"]?.string,
           let data = Data(base64Encoded: base64.replacingOccurrences(of: #"^data:image/\w+;base64,"#, with: "", options: .regularExpression)) {
            attachment = try? Attachments.importImageData(data, name: "Generated image")
        }
        guard let attachment else { return }
        appendItem(DisplayItem(kind: .image, text: item["revisedPrompt"]?.string ?? "", attachments: [attachment]))
        onChange?(self)
    }

    private func codexTurnCompleted(_ turn: JSON?) {
        // Messages without an explicit phase: the last one is the answer, the rest narration.
        let unresolved = codexTurnMessageItems.filter { id in record.items.contains { $0.id == id && $0.phase == .streaming } }
        for (index, id) in unresolved.enumerated() {
            updateItem(id) { $0.phase = index == unresolved.count - 1 ? .final : .commentary }
        }
        switch turn?["status"]?.string {
        case "interrupted":
            skipFinishedAlert = true
            notice(stoppingToSend ? "Stopped to take your message." : "Stopped.")
            // "Send Now": the queued message starts the next turn right away.
            let sendQueued = stoppingToSend
            stoppingToSend = false
            codexFinish(startQueued: sendQueued, allowSendNext: false)
        case "failed":
            notice("Codex hit an error: \(turn?["error"]?["message"]?.string ?? "unknown error")")
            codexFinish(startQueued: false, allowSendNext: false)
        default:
            if codexStopRequested {
                skipFinishedAlert = true
                notice(stoppingToSend ? "Stopped to take your message." : "Stopped.")
                let sendQueued = stoppingToSend
                stoppingToSend = false
                codexFinish(startQueued: sendQueued, allowSendNext: false)
            } else {
                codexFinish(startQueued: true, allowSendNext: true)
            }
        }
    }

    // MARK: - Approvals

    private func handleCodexRequest(method: String, params: JSON, id: JSON) {
        switch method {
        case "item/tool/requestUserInput":
            let questions = (params["questions"]?.array ?? []).enumerated().map { index, q in
                AgentQuestion(id: q["id"]?.string ?? "q\(index)", header: q["header"]?.string ?? "",
                              question: q["question"]?.string ?? "",
                              options: (q["options"]?.array ?? []).map { .init(label: $0["label"]?.string ?? "", detail: $0["description"]?.string ?? "") },
                              multiSelect: false, isSecret: q["isSecret"]?.bool ?? false)
            }
            appendItem(DisplayItem(kind: .questions, requestID: id, approvalState: .pending, questions: questions))
        case "item/commandExecution/requestApproval":
            let reason = params["reason"]?.string
            appendItem(DisplayItem(
                kind: .approval,
                text: reason ?? "Codex wants to run a command",
                detail: params["command"]?.string,
                requestID: id,
                approvalState: .pending
            ))
        case "item/fileChange/requestApproval":
            let files = params["itemId"]?.string.flatMap { codexItems[$0] }
                .flatMap { itemID in record.items.first { $0.id == itemID }?.text }
            appendItem(DisplayItem(
                kind: .approval,
                text: params["reason"]?.string ?? "Codex wants to change files",
                detail: files,
                requestID: id,
                approvalState: .pending
            ))
        default:
            server.respondError(to: id, message: "Chatterbox can't answer \(method) yet.")
        }
        onChange?(self)
    }

    /// Sends answers keyed by question id; skipping sends none.
    func codexAnswer(_ itemID: UUID, answers: [String: [String]]?) {
        guard let item = record.items.first(where: { $0.id == itemID }),
              item.approvalState == .pending, let requestID = item.requestID else { return }
        let wire = (answers ?? [:]).mapValues { JSON.object(["answers": .array($0.map(JSON.string))]) }
        server.respond(to: requestID, result: ["answers": .object(wire)])
        updateItem(itemID) {
            $0.answers = answers
            $0.approvalState = answers == nil ? .denied : .approved
        }
        onChange?(self)
    }

    func codexResolveApproval(_ itemID: UUID, _ decision: DisplayItem.ApprovalState) {
        guard let item = record.items.first(where: { $0.id == itemID }),
              item.approvalState == .pending, let requestID = item.requestID else { return }
        let wire: String
        switch decision {
        case .approved: wire = "accept"
        case .approvedForSession: wire = "acceptForSession"
        default: wire = "decline"
        }
        server.respond(to: requestID, result: ["decision": .string(wire)])
        updateItem(itemID) { $0.approvalState = decision }
        onChange?(self)
    }

    // MARK: - Helpers

    private func codexEffectiveModeID(_ settings: CodexSettings) -> String {
        record.isReadOnlySidechat ? PermissionModes.readOnlyMode(for: .codex) : settings.modeID
    }

    func sandboxPolicy(_ settings: CodexSettings) -> JSON {
        if record.isReadOnlySidechat, let sidechat = ensureSidechatWorkspace() {
            return [
                "type": "workspaceWrite",
                "writableRoots": [.string(sidechat.path)],
                "networkAccess": true,
                "excludeTmpdirEnvVar": false,
                "excludeSlashTmp": false,
            ]
        }
        switch codexEffectiveModeID(settings) {
        case "fullAccess":
            return ["type": "dangerFullAccess"]
        case "readOnly":
            return ["type": "readOnly", "networkAccess": false]
        default:
            return [
                "type": "workspaceWrite",
                "writableRoots": [.string(codexFolder(settings))],
                "networkAccess": false,
                "excludeTmpdirEnvVar": false,
                "excludeSlashTmp": false,
            ]
        }
    }

    /// Full access and kernel-sandboxed local Planning Sidechats never ask; every other mode asks.
    func approvalPolicy(_ settings: CodexSettings) -> JSON {
        if record.isReadOnlySidechat, runMachine == nil {
            return "never"
        }
        return codexEffectiveModeID(settings) == "fullAccess" ? "never" : "on-request"
    }

    private static func textInput(_ text: String) -> JSON {
        ["type": "text", "text": .string(text), "text_elements": []]
    }

    /// Status line for a Codex tool item, or nil for items that aren't shown.
    // MARK: - Helper agents

    /// Subagents show as background tasks while they work. Codex reports them two ways:
    /// `subAgentActivity` items, and the states in a `collabAgentToolCall` (spawnAgent, wait…).
    private func codexTrackHelpers(_ item: JSON) {
        switch item["type"]?.string {
        case "subAgentActivity":
            guard let thread = item["agentThreadId"]?.string else { return }
            switch item["kind"]?.string {
            case "started": codexHelperStarted(thread, name: Self.helperName(item))
            case "completed": finishBackgroundTask(thread)
            case "interrupted":
                finishBackgroundTask(thread, failed: true)
                server.unregister(thread: thread)
            default: break
            }
        case "collabAgentToolCall":
            for (thread, state) in item["agentsStates"]?.object ?? [:] {
                switch state["status"]?.string {
                case "pendingInit", "running":
                    let prompt = item["prompt"]?.string.map { $0.count > 60 ? String($0.prefix(59)) + "\u{2026}" : $0 }
                    codexHelperStarted(thread, name: prompt)
                case "completed":
                    finishBackgroundTask(thread)
                    server.unregister(thread: thread)
                case "errored", "interrupted", "shutdown", "notFound":
                    finishBackgroundTask(thread, failed: true)
                    server.unregister(thread: thread)
                default: break
                }
            }
        default:
            break
        }
    }

    /// Shows the helper and follows its own thread, whose events name what it's doing now.
    private func codexHelperStarted(_ thread: String, name: String?) {
        if !backgroundTasks.contains(where: { $0.id == thread }) {
            addBackgroundTask(BackgroundTask(id: thread, kind: .agent, title: name ?? "Helper agent", detached: true))
        }
        server.register(thread: thread) { [weak self] method, params, requestID in
            self?.codexHelperEvent(thread, method: method, params: params, requestID: requestID)
        }
    }

    private func codexHelperEvent(_ thread: String, method: String, params: JSON, requestID: JSON?) {
        // A helper asking to run a command asks here, in the chat that started it.
        if requestID != nil {
            handleCodex(method: method, params: params, requestID: requestID)
            return
        }
        switch method {
        case "item/started":
            if let item = params["item"], let label = Self.label(for: item) {
                updateBackgroundTask(thread) { $0.detail = label }
            }
        case "turn/completed":
            finishBackgroundTask(thread, failed: params["turn"]?["status"]?.string == "failed")
            server.unregister(thread: thread)
        default:
            break
        }
    }

    /// "pong" for a helper at "/root/pong".
    private static func helperName(_ item: JSON) -> String? {
        guard let path = item["agentPath"]?.string, !path.isEmpty else { return nil }
        return (path as NSString).lastPathComponent
    }

    private static func shortCommand(_ command: String) -> String {
        // Codex wraps commands as `/bin/zsh -lc '…'`; the part inside is what was asked for.
        var text = command
        if let range = text.range(of: #"^/bin/(z|ba)?sh -lc '(.*)'$"#, options: .regularExpression) {
            text = String(text[range]).replacingOccurrences(of: #"^/bin/(z|ba)?sh -lc '"#, with: "", options: .regularExpression)
            text.removeLast()
        }
        return text.count > 80 ? String(text.prefix(79)) + "\u{2026}" : text
    }

    /// Which tool a Codex item is, for the tools-used line (see DisplayItem.tool).
    static func toolKey(for item: JSON) -> String? {
        switch item["type"]?.string {
        case "commandExecution": "shell"
        case "fileChange": "file edits"
        case "mcpToolCall": "mcp:\(item["server"]?.string ?? "?")/\(item["tool"]?.string ?? "?")"
        case "dynamicToolCall": item["tool"]?.string
        case "webSearch": "web search"
        case "imageGeneration": "image generation"
        default: nil
        }
    }

    private static func label(for item: JSON) -> String? {
        switch item["type"]?.string {
        case "commandExecution":
            return "Running `\(shortCommand(item["command"]?.string ?? ""))`"
        case "fileChange":
            let paths = (item["changes"]?.array ?? []).compactMap { $0["path"]?.string }
            let names = paths.map { ($0 as NSString).lastPathComponent }
            if names.isEmpty { return "Editing files" }
            return "Editing " + (names.count > 3 ? names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more" : names.joined(separator: ", "))
        case "mcpToolCall":
            return "Using \(item["tool"]?.string ?? "a tool") from \(item["server"]?.string ?? "an MCP server")"
        case "dynamicToolCall":
            return "Using \(item["tool"]?.string ?? "a tool")"
        case "webSearch":
            if let query = item["query"]?.string, !query.isEmpty { return "Searching the web for \u{201C}\(query)\u{201D}" }
            return "Searching the web"
        case "imageGeneration":
            return "Generating an image"
        case "contextCompaction":
            return "Summarizing earlier conversation to make room"
        case "subAgentActivity":
            let name = helperName(item).map { " \u{201C}\($0)\u{201D}" } ?? ""
            switch item["kind"]?.string {
            case "started": return "Started helper agent\(name)"
            case "completed": return "Helper agent\(name) finished"
            case "interrupted": return "Helper agent\(name) stopped"
            default: return "Sent helper agent\(name) a message"
            }
        case "collabAgentToolCall":
            switch item["tool"]?.string {
            case "spawnAgent": return "Starting a helper agent"
            case "wait": return "Waiting on helper agents"
            case "closeAgent", "interruptAgent": return "Stopping a helper agent"
            case "listAgents": return "Checking on helper agents"
            default: return "Messaging a helper agent"
            }
        default:
            return nil
        }
    }
}
