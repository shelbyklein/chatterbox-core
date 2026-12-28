import Foundation

/// The Gemini backend: Google's Antigravity CLI (`agy acp`), one process per chat, signed in
/// with the user's Google account. agy runs the agent loop, tools and history (its session,
/// `record.gemini.sessionId`); this side sends prompts, answers permission requests, and maps
/// its `session/update` stream onto the transcript. Protocol notes: plans/gemini-agent.md.
extension ChatSession {
    // MARK: - Sending

    /// Cumulative inline media budget for the current Gemini (`agy`) session; nil on Claude/Codex.
    var geminiMediaBudget: GeminiMediaBudget? {
        guard record.backend == .gemini else { return nil }
        let exceeded = record.gemini?.mediaBudgetExceeded == true
        if let tracked = record.gemini?.inlineMediaBytes {
            return GeminiMediaBudget(bytes: exceeded ? max(tracked, GeminiMediaBudget.limit) : tracked, exceeded: exceeded)
        }
        if record.gemini?.sessionId != nil {
            // Backfill pre-existing Gemini sessions created before media tracking existed.
            let images = record.items.filter { $0.kind == .user }
                .flatMap { $0.attachments ?? [] }
                .filter { $0.kind == .image }
            let estimated = Attachments.usage(images).bytes
            return GeminiMediaBudget(bytes: exceeded ? max(estimated, GeminiMediaBudget.limit) : estimated, exceeded: exceeded)
        }
        return GeminiMediaBudget(bytes: 0, exceeded: false)
    }

    /// Resets this thread's Gemini session in-place so cumulative inline media returns to 0 / 24 MB.
    /// The next message opens a fresh Gemini session caught up on the text transcript—working for
    /// every Gemini chat, including project threads that can't be forked.
    func clearGeminiMedia() {
        guard record.backend == .gemini, !isRunning else { return }
        if RuntimeClient.usesDaemon {
            if record.gemini == nil { record.gemini = GeminiSettings.newChat() }
            record.gemini?.sessionId = nil
            record.gemini?.inlineMediaBytes = 0
            record.gemini?.mediaBudgetExceeded = nil
            record.geminiHost = nil
            record.geminiSeenThrough = nil
            RuntimeClient.shared.command("clearGeminiMedia", body: ["chatID": .string(id.uuidString)])
            onChange?(self)
            return
        }
        geminiProcess?.onMessage = nil
        geminiProcess?.terminate()
        geminiProcess = nil
        geminiSessionReady = false
        geminiPromptRequestID = nil
        if record.gemini == nil { record.gemini = GeminiSettings.newChat() }
        record.gemini?.sessionId = nil
        record.gemini?.inlineMediaBytes = 0
        record.gemini?.mediaBudgetExceeded = nil
        record.geminiHost = nil
        record.geminiSeenThrough = nil
        notice("Cleared Gemini\u{2019}s inline media (0 / 24 MB). Your next message continues this thread in a fresh Gemini session.")
        onChange?(self)
    }

    func geminiSend(_ message: UserMessage) {
        if !isRunning { setTitleIfNeeded(message) }
        let earlierItems = record.items.count
        // agy takes one prompt at a time: a message sent mid-reply waits for the next turn.
        if isRunning {
            let item = appendUserItem(message, steered: true)
            geminiQueue.append((message, item))
            onChange?(self)
            return
        }
        appendUserItem(message, steered: false)
        isRunning = true
        geminiStopRequested = false
        claudePlanItem = nil
        onChange?(self)
        Task { await geminiDeliver(message, earlierItems: earlierItems) }
    }

    private func geminiDeliver(_ message: UserMessage, earlierItems: Int) async {
        do {
            let (process, sessionID) = try await geminiEnsureSession(earlierItems: earlierItems)
            let message = Attachments.prepared(message, for: .gemini)
            let pictures = message.attachments.filter { $0.kind == .image }
            let images = pictures.isEmpty ? [] : await Task.detached(priority: .userInitiated) {
                pictures.compactMap(Attachments.inlineImage)
            }.value
            geminiTurn += 1
            geminiLastActivity = Date()
            if !images.isEmpty {
                let sentBytes = images.reduce(0) { $0 + $1.data.count }
                let prior = record.gemini?.inlineMediaBytes ?? geminiMediaBudget?.bytes ?? 0
                record.gemini?.inlineMediaBytes = prior + sentBytes
            }
            geminiPromptRequestID = process.requestNow("session/prompt", ["sessionId": .string(sessionID), "prompt": .array(geminiContent(for: message, images: images))])
            geminiWatchQuiet()
        } catch {
            isRunning = false
            noteGeminiError(error.localizedDescription)
        }
        onChange?(self)
    }

    /// The prompt's blocks: what the agent should know first (a handoff, changed
    /// instructions), then the message and its pictures.
    /// Read originals off the main thread. Larger pictures and other files go as paths.
    func geminiContent(for message: UserMessage, images: [(data: Data, mediaType: String)]? = nil) -> [JSON] {
        let message = images == nil ? Attachments.prepared(message, for: .gemini) : message
        var preamble: [String] = []
        if let shell = takeShellContext() { preamble.append(shell) }
        if let handoff = record.pendingHandoff {
            preamble.append(handoff)
            record.pendingHandoff = nil
        }
        if record.sentPersonality != record.personality {
            preamble.append(Prompts.personalitySpec(record.personality))
            record.sentPersonality = record.personality
        }
        if (record.instructionsVersion ?? 1) < Prompts.instructionsVersion {
            preamble.append(Prompts.instructionsUpdate(from: record.instructionsVersion ?? 1, workThreads: record.isInProject))
            record.instructionsVersion = Prompts.instructionsVersion
        }
        let user = Prompts.userInstructions
        if user != (record.sentUserInstructions ?? "") {
            preamble.append(Prompts.userInstructionsUpdate(user))
            record.sentUserInstructions = user
        }
        if let studioUpdate = takeStudioInstructionsUpdate() { preamble.append(studioUpdate) }
        if let hubUpdate = takeHubContextUpdate() { preamble.append(hubUpdate) }
        if let status = takeSpaceStatusUpdate() { preamble.append(status) }
        if let tagsUpdate = takeContextTagsUpdate() { preamble.append(tagsUpdate) }
        if let profile = takeAgentProfileUpdate() { preamble.append(profile) }
        if let brief = takeBriefUpdate() { preamble.append(brief) }
        if let secrets = takeSecretsUpdate() { preamble.append(secrets) }
        if let computer = takeComputerUpdate() { preamble.append(computer) }
        if let draftEdits = takeDraftEditsUpdate() { preamble.append(draftEdits) }

        var blocks: [JSON] = preamble.map { ["type": "text", "text": .string($0)] }
        var text = message.text
        let files = message.attachments.filter { $0.kind != .image }
        if !files.isEmpty {
            let list = files.map { "- \($0.name): \($0.path)" }.joined(separator: "\n")
            text += (text.isEmpty ? "" : "\n\n") + "Attached files (read them from these paths):\n" + list
        }
        if !text.isEmpty { blocks.append(["type": "text", "text": .string(text)]) }
        let inline = images ?? message.attachments.filter { $0.kind == .image }.compactMap(Attachments.inlineImage)
        for image in inline {
            blocks.append(["type": "image", "mimeType": .string(image.mediaType), "data": .string(image.data.base64EncodedString())])
        }
        return blocks
    }

    /// The next message that waited for the reply to end.
    func sendNextQueuedGemini() {
        guard !geminiQueue.isEmpty, !isRunning else { return }
        let next = geminiQueue.removeFirst()
        markPickedUp(next.item)
        isRunning = true
        geminiStopRequested = false
        onChange?(self)
        Task { await geminiDeliver(next.message, earlierItems: record.items.count) }
    }

    // MARK: - Process and session

    var geminiWorkingFolder: String {
        record.boundFolder ?? AppPreferences.defaults.string(forKey: "codexFolder") ?? NSHomeDirectory()
    }

    /// This chat's agy process and an open session in it: started, initialized, and the
    /// chat's session resumed (or a new one, told the instructions and caught up on the chat).
    func geminiEnsureSession(earlierItems: Int) async throws -> (GeminiACPProcess, String) {
        if let starting = geminiStarting { try await starting.value }
        if let process = geminiProcess, process.isRunning, geminiSessionReady, let id = record.gemini?.sessionId {
            if ToolScopes.fingerprint(for: self) == geminiToolsFingerprint,
               SecretVault.shared.fingerprint(for: self) == geminiSecretsFingerprint {
                return (process, id)
            }
            // Tools or Secrets changed: restart agy so the resumed session gets the new MCP servers and env.
            releaseGeminiProcess()
        }
        let task = Task { @MainActor in try await self.geminiStartSession(earlierItems: earlierItems) }
        geminiStarting = task
        defer { geminiStarting = nil }
        try await task.value
        guard let process = geminiProcess, let id = record.gemini?.sessionId else {
            throw GeminiError(message: "Gemini didn't open a session.")
        }
        return (process, id)
    }

    private func geminiStartSession(earlierItems: Int) async throws {
        if record.gemini == nil { record.gemini = GeminiSettings.newChat() }
        let tools = ToolScopes.effective(for: self)
        let mcpServers = geminiToolsMCPServers(tools)
        geminiToolsFingerprint = ToolScopes.fingerprint(for: self)
        geminiSecretsFingerprint = SecretVault.shared.fingerprint(for: self)
        let process: GeminiACPProcess
        if let running = geminiProcess, running.isRunning {
            process = running
        } else {
            process = makeGeminiProcess()
            let resolvedTags = ContextTags.resolvedTags(for: self)
            let resolvedHub = Hubs.resolved(for: self)
            let capabilitiesDir = Prompts.ensureCapabilitiesShelf().path
            let sidechatDir = ensureSidechatWorkspace()?.path
            let addDirs = (geminiToolsSkillDir(tools).map { [$0] } ?? [])
                + [capabilitiesDir]
                + (sidechatDir.map { [$0] } ?? [])
                + ((record.threadFolder != nil ? studio?.folder : nil).map { [$0] } ?? [])
                + Hubs.extraMountDirectories(for: resolvedHub)
                + resolvedTags.map(\.folder).filter { FileManager.default.fileExists(atPath: $0) }
            try process.start(cwd: geminiWorkingFolder, environment: geminiLaunchEnvironment,
                              id: "gemini-\(id.uuidString)-\(UUID().uuidString.prefix(8))",
                              addDirs: addDirs)
            geminiProcess = process
            geminiSessionReady = false
            _ = try await process.request("initialize", [
                "protocolVersion": 1,
                "clientCapabilities": [
                    "fs": ["readTextFile": false, "writeTextFile": false],
                    "terminal": false,
                    "elicitation": ["form": [:]],
                ],
                "clientInfo": ["name": "Chatterbox", "version": "1"],
            ])
        }
        let cwd = geminiWorkingFolder
        var opened: JSON?
        if let saved = record.gemini?.sessionId {
            // Resume without replaying the conversation; older agy builds only load (replay).
            do {
                opened = try await process.request("session/resume", ["sessionId": .string(saved), "cwd": .string(cwd), "mcpServers": .array(mcpServers)])
            } catch {
                geminiReplaying = true
                defer { geminiReplaying = false }
                do {
                    opened = try await process.request("session/load", ["sessionId": .string(saved), "cwd": .string(cwd), "mcpServers": .array(mcpServers)])
                } catch {
                    // The saved session is gone: a new one, caught up on the chat.
                    record.gemini?.sessionId = nil
                    record.gemini?.inlineMediaBytes = nil
                    record.gemini?.mediaBudgetExceeded = nil
                    record.geminiSeenThrough = nil
                    notice("Couldn't reopen the earlier Gemini session; continuing in a new one, caught up on this chat.")
                }
            }
        }
        let sidechatDir = ensureSidechatWorkspace()?.path
        if record.isReadOnlySidechat, record.gemini?.sessionId != nil {
            // Resumed Gemini sessions otherwise keep their previous instructions.
            let instructions = Prompts.sidechatInstructions(projectFolder: record.boundFolder, sidechatFolder: sidechatDir)
            record.pendingHandoff = instructions + (record.pendingHandoff.map { "\n\n" + $0 } ?? "")
        }
        if record.gemini?.sessionId == nil {
            let result = try await process.request("session/new", ["cwd": .string(cwd), "mcpServers": .array(mcpServers)])
            guard let sessionID = result["sessionId"]?.string else { throw GeminiError(message: "Gemini didn't open a session.") }
            record.gemini?.sessionId = sessionID
            record.gemini?.inlineMediaBytes = 0
            record.gemini?.mediaBudgetExceeded = nil
            opened = result
            // A new session knows nothing of this chat yet: its instructions, and what came before.
            let resolvedTags = ContextTags.resolvedTags(for: self)
            let resolvedHub = Hubs.resolved(for: self)
            var intro = Prompts.fullInstructions(record.personality, backend: .gemini, projectFolder: record.boundFolder,
                                                 studio: studio, brief: record.brief, workThreads: record.isInProject, agentID: record.agentID,
                                                 contextTags: resolvedTags, hubContext: resolvedHub, threadFolder: record.threadFolder,
                                                 readOnlySidechat: record.isReadOnlySidechat,
                                                 sidechatFolder: sidechatDir)
            if record.pendingHandoff == nil, earlierItems > 0 {
                let transcript = Self.transcript(record.items[0..<earlierItems])
                if !transcript.isEmpty {
                    intro += "\n\n" + Prompts.handoff(from: "", transcript: transcript, isWholeConversation: true,
                                                      toolsUsed: Self.toolsUsed(record.items[0..<earlierItems]))
                }
            }
            record.pendingHandoff = intro + (record.pendingHandoff.map { "\n\n" + $0 } ?? "")
            record.sentPersonality = record.personality
            record.sentUserInstructions = Prompts.userInstructions
            record.sentStudioInstructions = studio?.noteKey(threadFolder: record.threadFolder) ?? ""
            record.sentHubKey = Hubs.noteKey(for: resolvedHub)
            record.sentTagsKey = ContextTags.noteKey(for: resolvedTags)
            record.sentBrief = record.brief ?? ""
            record.instructionsVersion = Prompts.instructionsVersion
        }
        if let opened { GeminiModels.shared.update(from: opened) }
        lastAgentProfile = nil
        geminiSessionReady = true
        geminiApplySettings(process)
    }

    /// The chat's model, effort and mode, set on the open session.
    func geminiApplySettings(_ process: GeminiACPProcess? = nil) {
        guard let process = process ?? geminiProcess, process.isRunning, geminiSessionReady,
              let session = record.gemini?.sessionId else { return }
        if let model = record.gemini?.model {
            process.requestNow("session/set_config_option", ["sessionId": .string(session), "configId": "model", "value": .string(model)])
        }
        if let effort = record.gemini?.effort {
            process.requestNow("session/set_config_option", ["sessionId": .string(session), "configId": "thought_level", "value": .string(effort)])
        }
        process.requestNow("session/set_mode", ["sessionId": .string(session), "modeId": .string(Self.geminiAgyMode(geminiModeID))])
    }

    var geminiModeID: String {
        record.isReadOnlySidechat ? PermissionModes.readOnlyMode(for: .gemini) : (record.gemini?.mode ?? PermissionModes.defaultGemini)
    }

    /// Bypass is Chatterbox's own (it approves every request); agy runs it as Auto.
    static func geminiAgyMode(_ mode: String) -> String { mode == "bypass" ? "auto" : mode }

    /// A process wired to this chat, not yet started or attached.
    func makeGeminiProcess() -> GeminiACPProcess {
        let process = GeminiACPProcess()
        process.onMessage = { [weak self] message in
            guard let self else { return }
            if self.handleGemini(message) { self.onStreamed?(self) }
        }
        process.onExit = { [weak self] status, detail in self?.geminiProcessExited(status: status, detail: detail) }
        return process
    }

    var geminiLaunchEnvironment: [String: String] {
        var sessionEnv = ["CHATTERBOX_CHAT_ID": id.uuidString]
        if let agentID = record.agentID {
            sessionEnv["CHATTERBOX_AGENT_ID"] = agentID.uuidString
            sessionEnv["CHATTERBOX_AVATAR_KEY"] = avatarKey
            sessionEnv["CHATTERBOX_ASSISTANT_ID"] = agentID.uuidString
        }
        return SecretVault.shared.environment(for: self).merging(sessionEnv) { $1 }
    }

    /// agy sometimes never ends a long turn: it writes its answer, has a last thought, then
    /// goes silent with the prompt still open (2026-11-20 overnight, 2026-11-21 12:53), and a
    /// message sent next waits as "Queued". With an answer written, nothing running and
    /// nothing waiting on you, this long a silence ends the turn here; agy's process restarts
    /// and the next message resumes the same session.
    static var geminiQuietLimit: Duration = .seconds(180)
    static var geminiQuietCheck: Duration = .seconds(15)

    func geminiWatchQuiet() {
        let turn = geminiTurn
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: Self.geminiQuietCheck)
                guard let self, self.isRunning, self.geminiTurn == turn, self.record.backend == .gemini else { return }
                guard self.geminiTurnLooksFinished,
                      Date().timeIntervalSince(self.geminiLastActivity) >= Self.seconds(Self.geminiQuietLimit) else { continue }
                RuntimeHooks.note("Gemini went quiet after answering in \u{201C}\(self.title)\u{201D}; ended the turn and restarted its process")
                self.releaseGeminiProcess()
                self.finishGeminiTurn(stopReason: "end_turn", usage: nil)
                return
            }
        }
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// The turn has an answer, and nothing in it is still running or waiting on you.
    var geminiTurnLooksFinished: Bool {
        guard !geminiTextItems.isEmpty else { return false }
        let tools = Set(geminiToolItems.values)
        if record.items.contains(where: { tools.contains($0.id) && $0.toolState == .running }) { return false }
        if record.items.contains(where: { $0.approvalState == .pending }) { return false }
        guard let last = record.items.last(where: { $0.kind != .notice && $0.queued != true && !($0.kind == .user && $0.steered) }) else { return false }
        return last.kind == .assistant || last.kind == .thought
    }

    /// How long agy gets to confirm a Stop before Chatterbox ends the reply itself.
    static var geminiStopGrace: Duration = .seconds(10)

    func geminiInterrupt() {
        guard isRunning else { return }
        geminiStopRequested = true
        if let process = geminiProcess, let session = record.gemini?.sessionId {
            process.notify("session/cancel", ["sessionId": .string(session)])
        }
        // agy can wedge and ignore every cancel (2026-11-20: a finished reply never closed,
        // and twenty Stops went unanswered). If it hasn't confirmed in time, the reply ends
        // here and its process is restarted; the session stays, for the next message.
        let turn = geminiTurn
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.geminiStopGrace)
            guard let self, self.isRunning, self.geminiStopRequested, self.geminiTurn == turn else { return }
            RuntimeHooks.note("Gemini didn't confirm Stop in \u{201C}\(self.title)\u{201D}; ended the reply and restarted its process")
            self.releaseGeminiProcess()
            self.finishGeminiTurn(stopReason: "cancelled", usage: nil)
        }
    }

    /// Ends the process (not the session); the next message starts a new one that resumes it.
    func geminiRestartThread() throws {
        geminiProcess?.onMessage = nil
        geminiProcess?.terminate()
        geminiProcess = nil
        geminiSessionReady = false
        record.geminiHost = nil
        isRunning = false
        automaticTurn = false
        stoppingToSend = false
        pendingSendNowIDs = []
        markRunningToolsFailed()
        expirePendingApprovals()
        geminiQueue = []
        geminiResetTurn()
        onChange?(self)
    }

    /// Ends an idle process; its session stays, for the next message's process to resume.
    func releaseGeminiProcess() {
        geminiProcess?.terminate()
        geminiProcess = nil
        geminiSessionReady = false
        record.geminiHost = nil
    }

    /// A new folder means a new agy session, caught up on the conversation so far.
    func geminiWorkingFolderChanged() {
        guard record.gemini?.sessionId != nil || geminiProcess != nil else { return }
        geminiProcess?.terminate()
        geminiProcess = nil
        geminiSessionReady = false
        record.gemini?.sessionId = nil
        record.gemini?.inlineMediaBytes = nil
        record.gemini?.mediaBudgetExceeded = nil
        record.geminiSeenThrough = nil
        if isRunning { isRunning = false }
    }

    // MARK: - Live settings

    func setGeminiModel(_ model: String) {
        if let remoteCommand { remoteCommand("settings", ["geminiModel": .string(model)]); return }
        guard model != record.gemini?.model else { return }
        if record.gemini == nil { record.gemini = GeminiSettings.newChat() }
        record.gemini?.model = model
        geminiApplySettings()
        if record.backend == .gemini { noteSettingsChange() }
        onChange?(self)
    }

    func setGeminiEffort(_ effort: String) {
        if let remoteCommand { remoteCommand("settings", ["geminiEffort": .string(effort)]); return }
        guard effort != record.gemini?.effort else { return }
        if record.gemini == nil { record.gemini = GeminiSettings.newChat() }
        record.gemini?.effort = effort.isEmpty ? nil : effort
        geminiApplySettings()
        if record.backend == .gemini { noteSettingsChange() }
        onChange?(self)
    }

    // MARK: - Stream

    /// Returns true when the message streamed transcript content that needs a throttled `onStreamed` pulse.
    private func handleGemini(_ message: JSON) -> Bool {
        if let method = message["method"]?.string {
            switch method {
            case "session/update":
                guard !geminiReplaying, message["params"]?["sessionId"]?.string == record.gemini?.sessionId else { return false }
                geminiLastActivity = Date()
                return geminiUpdate(message["params"]?["update"] ?? [:])
            case "session/request_permission":
                geminiLastActivity = Date()
                guard let id = message["id"] else { return false }
                geminiPermission(id: id, params: message["params"] ?? [:])
            case "elicitation/create":
                guard let id = message["id"] else { return false }
                geminiElicitation(id: id, params: message["params"] ?? [:])
            default:
                // Requests we don't serve (files, terminals: not offered at initialize).
                if let id = message["id"] { geminiProcess?.respondError(to: id, code: -32601, message: "Not supported by Chatterbox.") }
            }
            return false
        }
        // A reply. Only a prompt's carries a stop reason, or matches the active prompt request id.
        if let stop = message["result"]?["stopReason"]?.string {
            finishGeminiTurn(stopReason: stop, usage: message["result"]?["usage"])
        } else if let promptID = geminiPromptRequestID, message["id"]?.string == promptID, isRunning {
            if let error = message["error"] {
                noteGeminiError(error["message"]?.string ?? "unknown error")
                finishGeminiTurn(stopReason: "error", usage: nil)
            } else if message["result"] != nil {
                finishGeminiTurn(stopReason: "end_turn", usage: message["result"]?["usage"])
            }
        } else if let error = message["error"], isRunning, message["id"] != nil, geminiTextItems.isEmpty, geminiToolItems.isEmpty {
            // A prompt agy refused outright (quota, sign-in).
            noteGeminiError(error["message"]?.string ?? "unknown error")
            finishGeminiTurn(stopReason: "error", usage: nil)
        }
        return false
    }

    /// Surfaces Gemini errors and marks the session's inline media cap as full when agy hits 24 MiB.
    func noteGeminiError(_ message: String) {
        let lower = message.lowercased()
        if lower.contains("inline media budget exceeded") || lower.contains("media exceeds limit") {
            let current = record.gemini?.inlineMediaBytes ?? 0
            if record.gemini == nil { record.gemini = GeminiSettings.newChat() }
            record.gemini?.mediaBudgetExceeded = true
            record.gemini?.inlineMediaBytes = max(current, GeminiMediaBudget.limit)
            notice("Gemini\u{2019}s 24 MB inline media limit is full for this session. Use Clear Media (or Fork) to continue in a fresh Gemini session.")
            return
        }
        notice("Gemini reported a problem: \(message)")
    }

    private func geminiUpdate(_ update: JSON) -> Bool {
        switch update["sessionUpdate"]?.string {
        case "agent_message_chunk":
            guard let text = update["content"]?["text"]?.string else { return false }
            if !isRunning { isRunning = true }
            geminiThoughtItem = nil
            if let item = geminiTextItem {
                updateItem(item) { $0.text += text }
            } else {
                let item = appendItem(DisplayItem(kind: .assistant, text: text, phase: .streaming))
                geminiTextItem = item
                geminiTextItems.append(item)
            }
            return true
        case "agent_thought_chunk":
            guard let text = update["content"]?["text"]?.string else { return false }
            if let item = geminiThoughtItem {
                updateItem(item) { $0.text += text }
            } else {
                geminiThoughtItem = appendItem(DisplayItem(kind: .thought, text: text))
            }
            return true
        case "tool_call":
            guard let callID = update["toolCallId"]?.string else { return false }
            observeGeminiEdit(update, id: callID)
            // Anything said before a tool call was narration, not the answer.
            markGeminiTextAsCommentary()
            geminiTextItem = nil
            geminiThoughtItem = nil
            if let item = geminiToolItems[callID] {
                updateItem(item) { Self.applyGeminiTool(update, to: &$0) }
            } else {
                var row = DisplayItem(kind: .tool, text: Self.geminiToolLabel(update))
                Self.applyGeminiTool(update, to: &row)
                geminiToolItems[callID] = appendItem(row)
            }
            if let subagent = Self.geminiSubagentTask(from: update, callID: callID) {
                addBackgroundTask(subagent)
            }
            return true
        case "tool_call_update":
            guard let callID = update["toolCallId"]?.string else { return false }
            observeGeminiEdit(update, id: callID)
            guard let item = geminiToolItems[callID] else { return false }
            updateItem(item) { Self.applyGeminiTool(update, to: &$0) }
            let status = update["status"]?.string
            if status == "completed" || status == "failed" {
                if backgroundTasks.contains(where: { $0.id == callID }) {
                    finishBackgroundTask(callID, failed: status == "failed")
                }
            } else if let subagent = Self.geminiSubagentTask(from: update, callID: callID) {
                if backgroundTasks.contains(where: { $0.id == callID }) {
                    updateBackgroundTask(callID) {
                        if let detail = subagent.detail { $0.detail = detail }
                    }
                } else {
                    addBackgroundTask(subagent)
                }
            }
            if status == "completed", update["kind"]?.string == "edit",
               let path = update["locations"]?.array?.first?["path"]?.string {
                showWrittenFile(path)
            }
            return true
        case "plan":
            let steps = (update["entries"]?.array ?? []).compactMap { entry -> PlanStep? in
                guard let text = entry["content"]?.string else { return nil }
                return PlanStep(step: text, status: entry["status"]?.string ?? "pending")
            }
            showPlan(steps)
            return true
        case "usage_update":
            if let used = update["used"]?.int, used > 0 {
                contextUsage[.gemini] = ContextUsage(used: used, window: update["size"]?.int ?? contextUsage[.gemini]?.window)
            }
            return false
        default:
            return false
        }
    }

    /// "Edit hello.txt", "Run npm test": agy's own title for the call.
    static func geminiToolLabel(_ call: JSON) -> String {
        let title = call["title"]?.string ?? call["name"]?.string ?? "Tool"
        // agy titles a file "File hello.txt", or by a path relative to where it ran from
        // ("File ../../../../tmp/…"): named here by what's done to it.
        if let path = call["locations"]?.array?.first?["path"]?.string {
            let name = URL(fileURLWithPath: path).lastPathComponent
            switch call["kind"]?.string {
            case "edit": return "Edit \(name)"
            case "read": return "Read \(name)"
            case "delete": return "Delete \(name)"
            default: break
            }
        }
        return title
    }

    private func observeGeminiEdit(_ call: JSON, id: String) {
        let key = "gemini:" + id
        let input = call["rawInput"] ?? call["args"]
        let isEdit = call["kind"]?.string == "edit"
        var paths = isEdit ? (call["locations"]?.array ?? []).compactMap { $0["path"]?.string } : []
        if isEdit, paths.isEmpty, let file = input?["Path"]?.string ?? input?["file_path"]?.string ?? input?["path"]?.string {
            paths.append(file)
        }
        for entry in call["content"]?.array ?? [] where entry["type"]?.string == "diff" {
            if let file = entry["path"]?.string { paths.append(file) }
        }
        switch call["status"]?.string {
        case "completed": finishContextEdit(key, success: true, paths: paths)
        case "failed", "cancelled": finishContextEdit(key, success: false)
        default:
            trackContextEdit(key, paths: paths, command: input?["command"]?.string ?? input?["CommandLine"]?.string)
        }
    }

    private static func applyGeminiTool(_ call: JSON, to row: inout DisplayItem) {
        if call["title"] != nil { row.text = geminiToolLabel(call) }
        switch call["status"]?.string {
        case "completed": row.toolState = .done
        case "failed": row.toolState = .failed
        default: break
        }
    }

    /// Recognizes agy's `invoke_subagent` tool calls so active Gemini subagents surface as
    /// background tasks (and nested pills on cards) alongside Claude and Codex subagents.
    private static func geminiSubagentTask(from call: JSON, callID: String) -> BackgroundTask? {
        let name = (call["name"]?.string ?? "").lowercased()
        let rawTitle = call["title"]?.string ?? ""
        let lowerTitle = rawTitle.lowercased()
        guard name == "invoke_subagent" || lowerTitle.contains("invoke_subagent") || lowerTitle.hasPrefix("subagent") else {
            return nil
        }
        let input = call["rawInput"] ?? call["args"]
        let role = input?["Role"]?.string ?? input?["role"]?.string
        let typeName = input?["TypeName"]?.string ?? input?["typeName"]?.string
        let title = (role?.isEmpty == false ? role : nil)
            ?? (typeName?.isEmpty == false ? typeName : nil)
            ?? (rawTitle.isEmpty || lowerTitle == "run invoke_subagent" ? "Subagent" : rawTitle)
        let prompt = (input?["Prompt"]?.string ?? input?["prompt"]?.string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = prompt.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
        return BackgroundTask(id: callID, kind: .agent, title: title, detail: detail, detached: false)
    }

    private func markGeminiTextAsCommentary() {
        for id in geminiTextItems {
            updateItem(id) { if $0.phase == .streaming { $0.phase = .commentary } }
        }
    }

    func geminiResetTurn() {
        geminiTextItem = nil
        geminiThoughtItem = nil
        geminiTextItems = []
        geminiToolItems = [:]
        geminiStopRequested = false
        geminiPromptRequestID = nil
    }

    func finishGeminiTurn(stopReason: String, usage: JSON?) {
        for id in geminiTextItems {
            updateItem(id) { if $0.phase != .final { $0.phase = .final } }
        }
        record.items.removeAll {
            ($0.kind == .assistant || $0.kind == .thought) && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let allowSendNext = !geminiStopRequested && stopReason != "cancelled" && stopReason != "error" && stopReason != "refusal"
        if geminiStopRequested || stopReason == "cancelled" {
            skipFinishedAlert = true
            notice(stoppingToSend ? "Stopped to take your message." : "Stopped.")
            stoppingToSend = false
            markRunningToolsFailed()
        } else if stopReason == "refusal" {
            notice("Gemini declined to continue.")
        } else if stopReason == "max_tokens" || stopReason == "max_turn_requests" {
            notice("Gemini stopped at its limit for one reply. Send a message to continue.")
        }
        markRunningToolsFailed()
        clearBackgroundTasks { !$0.detached }
        expirePendingApprovals()
        geminiResetTurn()
        isRunning = false
        record.updatedAt = Date()
        turnEnded()
        onChange?(self)
        GeminiUsage.shared.refreshIfStale()
        dispatchPendingSendNowIfNeeded(allowSendNext: allowSendNext)
    }

    private func geminiProcessExited(status: Int32, detail: String) {
        geminiProcess = nil
        geminiSessionReady = false
        let lower = detail.lowercased()
        if lower.contains("login") || lower.contains("sign in") || lower.contains("auth") {
            notice("Gemini needs you to sign in: run `agy` in Terminal and log in with Google, then send your message again.")
        } else if isRunning || status != 0 {
            notice("Gemini stopped unexpectedly (exit \(status))\(detail.isEmpty ? "." : ": \(detail)")")
        }
        markRunningToolsFailed()
        clearBackgroundTasks { _ in true }
        expirePendingApprovals()
        if geminiStopRequested { skipFinishedAlert = true }
        pendingSendNowIDs = []
        stoppingToSend = false
        geminiQueue = []
        geminiResetTurn()
        isRunning = false
        onChange?(self)
    }

    // MARK: - Permission requests

    /// Automatic permission decision for a Planning Sidechat in Gemini (`agy`).
    func geminiSidechatAllow(call: JSON) -> Bool {
        let sidechatDir = ensureSidechatWorkspace()?.path
        let kind = (call["kind"]?.string ?? "").lowercased()
        let name = (call["name"]?.string ?? "").lowercased()
        let input = call["rawInput"] ?? call["args"] ?? [:]
        let isFileMutation = kind == "edit" || kind == "delete"
            || ["write_file", "edit_file", "replace_file_content", "multi_replace_file_content", "delete_file"].contains(name)
        if isFileMutation {
            var paths: [String] = []
            for loc in call["locations"]?.array ?? [] {
                if let path = loc["path"]?.string, !path.isEmpty { paths.append(path) }
            }
            for content in call["content"]?.array ?? [] where content["type"]?.string == "diff" {
                if let path = content["path"]?.string, !path.isEmpty { paths.append(path) }
            }
            for key in ["Path", "path", "file_path", "TargetFile", "target_file"] {
                if let path = input[key]?.string, !path.isEmpty { paths.append(path) }
            }
            return !paths.isEmpty && paths.allSatisfy {
                SidechatGuard.isWritablePath($0, workingFolder: geminiWorkingFolder, sidechatFolder: sidechatDir)
            }
        }
        let isCommand = kind == "execute" || ["run_command", "bash", "shell", "execute"].contains(name)
        if isCommand {
            let command = input["CommandLine"]?.string ?? input["command"]?.string ?? call["title"]?.string ?? ""
            return !SidechatGuard.blocksShellCommand(command, workingFolder: geminiWorkingFolder, sidechatFolder: sidechatDir)
        }
        return true
    }

    /// agy asks before an edit or command (per the mode). Bypass approves it here; Planning
    /// Sidechats auto-allow research/mockups and hard-block project edits; otherwise a card asks you.
    private func geminiPermission(id: JSON, params: JSON) {
        let options = params["options"]?.array ?? []
        let allowID = options.first { $0["kind"]?.string == "allow_once" }?["optionId"]?.string
            ?? options.first { $0["kind"]?.string?.hasPrefix("allow") == true }?["optionId"]?.string
        let rejectID = options.first { $0["kind"]?.string == "reject_once" }?["optionId"]?.string
            ?? options.first { $0["kind"]?.string?.hasPrefix("reject") == true }?["optionId"]?.string
        let call = params["toolCall"] ?? [:]
        if record.isReadOnlySidechat {
            if geminiSidechatAllow(call: call), let allowID {
                geminiProcess?.respond(to: id, ["outcome": ["outcome": "selected", "optionId": .string(allowID)]])
            } else if let rejectID {
                geminiProcess?.respond(to: id, ["outcome": ["outcome": "selected", "optionId": .string(rejectID)]])
            } else {
                geminiProcess?.respond(to: id, ["outcome": ["outcome": "cancelled"]])
            }
            return
        }
        if geminiModeID == "bypass", let allowID {
            geminiProcess?.respond(to: id, ["outcome": ["outcome": "selected", "optionId": .string(allowID)]])
            return
        }
        let title = "Gemini wants to " + Self.geminiToolLabel(call).prefix(1).lowercased() + Self.geminiToolLabel(call).dropFirst()
        var detail: [String] = []
        for content in call["content"]?.array ?? [] where content["type"]?.string == "diff" {
            let path = content["path"]?.string ?? ""
            detail.append(path + "\n" + (content["newText"]?.string ?? "").prefix(2000))
        }
        if detail.isEmpty, let input = call["rawInput"] ?? call["args"], let text = try? input.encoded() {
            detail.append(String(decoding: text, as: UTF8.self).prefix(2000).description)
        }
        let payload: JSON = ["id": id, "options": .array(options)]
        appendItem(DisplayItem(kind: .approval, text: title, detail: detail.isEmpty ? nil : detail.joined(separator: "\n\n"),
                               requestID: payload, approvalState: .pending))
        onChange?(self)
    }

    func geminiResolveApproval(_ itemID: UUID, _ decision: DisplayItem.ApprovalState) {
        guard let item = record.items.first(where: { $0.id == itemID }), item.approvalState == .pending,
              let payload = item.requestID, let requestID = payload["id"] else { return }
        guard let process = geminiProcess, process.isRunning else {
            updateItem(itemID) { $0.approvalState = .expired }
            notice("That request is no longer active, because Gemini restarted. Ask again to continue.")
            onChange?(self)
            return
        }
        let options = payload["options"]?.array ?? []
        func option(_ kinds: [String]) -> String? {
            for kind in kinds { if let id = options.first(where: { $0["kind"]?.string == kind })?["optionId"]?.string { return id } }
            return nil
        }
        let chosen: String?
        switch decision {
        case .approvedForSession: chosen = option(["allow_always", "allow_once"])
        case .approved: chosen = option(["allow_once", "allow_always"])
        default: chosen = option(["reject_once", "reject_always"])
        }
        if let chosen {
            process.respond(to: requestID, ["outcome": ["outcome": "selected", "optionId": .string(chosen)]])
        } else {
            process.respond(to: requestID, ["outcome": ["outcome": "cancelled"]])
        }
        updateItem(itemID) { $0.approvalState = decision }
        onChange?(self)
    }

    // MARK: - Questions (ACP elicitation/create)

    /// Maps an ACP `elicitation/create` form schema (such as agy's `ask_question` tool) onto a
    /// standard question card, keeping the field metadata on the item so answering never depends
    /// on in-memory state.
    private func geminiElicitation(id: JSON, params: JSON) {
        let properties = params["requestedSchema"]?["properties"]?.object ?? [:]
        // Pair `<key>` with `<key>_other` (agy's optional free-form companion field).
        let primaryKeys = properties.keys
            .filter { key in
                guard key.hasSuffix("_other") else { return true }
                let base = String(key.dropLast("_other".count))
                return properties[base] == nil
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        var questions: [AgentQuestion] = []
        var fieldsMeta: [String: JSON] = [:]

        for key in primaryKeys {
            guard let prop = properties[key] else { continue }
            let isArray = prop["type"]?.string == "array"
            let rawChoices = isArray
                ? (prop["items"]?["anyOf"]?.array ?? prop["items"]?["oneOf"]?.array ?? [])
                : (prop["oneOf"]?.array ?? prop["anyOf"]?.array ?? [])
            var options: [AgentQuestion.Option] = []
            var valueMap: [String: JSON] = [:]
            if !rawChoices.isEmpty {
                for choice in rawChoices {
                    let const = choice["const"]?.string ?? choice["title"]?.string ?? ""
                    let title = choice["title"]?.string ?? const
                    guard !title.isEmpty else { continue }
                    options.append(.init(label: title, detail: choice["description"]?.string ?? ""))
                    valueMap[title] = .string(const)
                }
            } else {
                let enumValues = (isArray ? prop["items"]?["enum"]?.array : prop["enum"]?.array) ?? []
                for entry in enumValues {
                    guard let value = entry.string, !value.isEmpty else { continue }
                    options.append(.init(label: value, detail: ""))
                    valueMap[value] = .string(value)
                }
            }
            let promptText = prop["title"]?.string ?? prop["description"]?.string ?? key
            let otherKey = properties[key + "_other"] != nil ? (key + "_other") : nil
            questions.append(AgentQuestion(id: key, header: "", question: promptText, options: options,
                                           multiSelect: isArray, isSecret: false))
            var meta: [String: JSON] = ["isArray": .bool(isArray), "map": .object(valueMap)]
            if let otherKey { meta["otherKey"] = .string(otherKey) }
            fieldsMeta[key] = .object(meta)
        }

        guard !questions.isEmpty else {
            geminiProcess?.respond(to: id, ["action": "decline"])
            return
        }
        let payload: JSON = ["id": id, "fields": .object(fieldsMeta)]
        appendItem(DisplayItem(kind: .questions, requestID: payload, approvalState: .pending, questions: questions))
        onChange?(self)
    }

    /// Sends answers (or a decline when skipped) back to an ACP `elicitation/create` request.
    func geminiAnswer(_ itemID: UUID, answers: [String: [String]]?) {
        guard let item = record.items.first(where: { $0.id == itemID }), item.approvalState == .pending,
              let payload = item.requestID, let requestID = payload["id"] else { return }
        guard let process = geminiProcess, process.isRunning else {
            updateItem(itemID) { $0.approvalState = .expired }
            notice("That request is no longer active, because Gemini restarted. Ask again to continue.")
            onChange?(self)
            return
        }
        if let answers {
            let fields = payload["fields"]?.object ?? [:]
            var content: [String: JSON] = [:]
            for (key, selected) in answers where !selected.isEmpty {
                let meta = fields[key]?.object ?? [:]
                let isArray = meta["isArray"]?.bool ?? false
                let otherKey = meta["otherKey"]?.string
                let valueMap = meta["map"]?.object ?? [:]
                var mapped: [String] = []
                var custom: [String] = []
                for choice in selected {
                    if let const = valueMap[choice]?.string {
                        mapped.append(const)
                    } else {
                        custom.append(choice)
                    }
                }
                if isArray {
                    if !mapped.isEmpty { content[key] = .array(mapped.map(JSON.string)) }
                    if !custom.isEmpty {
                        if let otherKey { content[otherKey] = .string(custom.joined(separator: ", ")) }
                        else { content[key] = .array((mapped + custom).map(JSON.string)) }
                    }
                } else {
                    if let first = mapped.first { content[key] = .string(first) }
                    if !custom.isEmpty {
                        if let otherKey { content[otherKey] = .string(custom.joined(separator: ", ")) }
                        else { content[key] = .string(custom.joined(separator: ", ")) }
                    }
                }
            }
            process.respond(to: requestID, ["action": "accept", "content": .object(content)])
        } else {
            process.respond(to: requestID, ["action": "decline"])
        }
        updateItem(itemID) {
            $0.answers = answers
            $0.approvalState = answers == nil ? .denied : .approved
        }
        onChange?(self)
    }
}
