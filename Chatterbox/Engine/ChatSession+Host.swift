import Foundation

/// Replies that outlive the app. Agent processes run in ChatterboxHost; each save records how
/// far their output had been handled, together with the turn's bookkeeping, so a relaunch
/// reattaches and replays the rest into exactly the state the saved transcript was in.
extension ChatSession {
    /// Brings the saved links up to date just before the record is written.
    func prepareForSave() {
        guard !awaitingHostResume else { return }
        redactSecrets()
        if let process = claudeProcess, process.isRunning, let id = process.hostID {
            record.claudeHost = HostLink(processID: id, offset: process.offset,
                                         running: isRunning && record.backend == .claude, claude: claudeTurnState)
        } else {
            record.claudeHost = nil
        }
        let server = codexServer
        if record.codex?.threadId == nil {
            record.codexHost = nil
        } else if server.isRunning, let id = server.hostID {
            record.codexHost = HostLink(processID: id, offset: server.offset,
                                        running: isRunning && record.backend == .codex, codex: codexTurnState)
        }
        // Otherwise Codex isn't running: the old link is kept, and found gone on the next launch.
        if let process = geminiProcess, process.isRunning, let id = process.hostID {
            record.geminiHost = HostLink(processID: id, offset: process.offset,
                                         running: isRunning && record.backend == .gemini, gemini: geminiTurnState)
        } else {
            record.geminiHost = nil
        }
    }

    private var geminiTurnState: GeminiTurnState {
        GeminiTurnState(sessionReady: geminiSessionReady, textItem: geminiTextItem, thoughtItem: geminiThoughtItem,
                        textItems: geminiTextItems, toolItems: geminiToolItems, planItem: claudePlanItem,
                        stopRequested: geminiStopRequested,
                        queuedItemIDs: geminiQueue.isEmpty ? nil : geminiQueue.map(\.item),
                        promptRequestID: geminiPromptRequestID)
    }

    private var claudeTurnState: ClaudeTurnState {
        ClaudeTurnState(render: claudeRender, toolItems: claudeToolItems,
                        toolCalls: claudeToolCalls.mapValues { .init(name: $0.name, input: $0.input) },
                        planItem: claudePlanItem, streamedMessages: claudeStreamedMessages.sorted(),
                        stopRequested: claudeStopRequested)
    }

    private var codexTurnState: CodexTurnState {
        CodexTurnState(turnID: codexTurnID, items: codexItems, planItems: codexPlanItems,
                       turnMessageItems: codexTurnMessageItems, stopRequested: codexStopRequested,
                       queuedItemIDs: pendingSteeringItems.isEmpty ? nil : pendingSteeringItems)
    }

    private func restoredQueuedEntries(savedIDs: [UUID]?) -> [(message: UserMessage, item: UUID)] {
        let items: [DisplayItem]
        if let savedIDs {
            let byID = Dictionary(uniqueKeysWithValues: record.items.map { ($0.id, $0) })
            items = savedIDs.compactMap { id in
                guard let row = byID[id], row.kind == .user, row.queued == true else { return nil }
                return row
            }
        } else {
            let lastTurn = record.items.lastIndex { $0.kind == .user && $0.queued != true } ?? -1
            let start = lastTurn + 1
            items = start < record.items.count
                ? record.items[start...].filter { $0.kind == .user && $0.queued == true }
                : []
        }
        return items.map { (UserMessage(text: $0.text, attachments: $0.attachments ?? []), $0.id) }
    }

    /// True when this chat's saved record points at processes in the host.
    var hasHostLinks: Bool { record.claudeHost != nil || record.codexHost != nil || record.geminiHost != nil }

    /// Reattaches to this chat's processes after launch. `processes` is the host's list (empty
    /// when no host is running). A process that ended while the app was closed still replays
    /// the rest of its log, so its final reply lands. Anything whose process is gone is settled.
    /// Codex's thread handler is registered here; the shared app-server is reattached after
    /// every chat has done this (`CodexAppServer.resume`).
    func resumeFromHost(_ processes: [HostProcess]) {
        ensureHistory()
        awaitingHostResume = false
        defer { resumeBackgroundWatches() }
        let ids = Set(processes.map(\.id))
        var claudeAlive = false, codexAlive = false, geminiAlive = false

        if let link = record.claudeHost {
            if ids.contains(link.processID) {
                if let state = link.claude {
                    claudeRender = state.render
                    claudeToolItems = state.toolItems
                    claudeToolCalls = state.toolCalls.mapValues { ($0.name, $0.input) }
                    claudePlanItem = state.planItem
                    claudeStreamedMessages = Set(state.streamedMessages)
                    claudeStopRequested = state.stopRequested
                }
                let process = makeClaudeProcess()
                claudeProcess = process
                if link.running { isRunning = true }
                do {
                    try process.attach(id: link.processID, from: link.offset)
                    claudeAlive = true
                } catch {
                    claudeProcess = nil
                    isRunning = false
                }
            }
            if !claudeAlive { record.claudeHost = nil }
        }

        if let link = record.codexHost, let thread = record.codex?.threadId {
            if ids.contains(link.processID), link.processID == codexServer.savedProcessID {
                if let state = link.codex {
                    codexTurnID = state.turnID
                    codexItems = state.items
                    codexPlanItems = state.planItems
                    codexTurnMessageItems = state.turnMessageItems
                    codexStopRequested = state.stopRequested
                    let restored = restoredQueuedEntries(savedIDs: state.queuedItemIDs)
                    pendingSteering = restored.map(\.message)
                    pendingSteeringItems = restored.map(\.item)
                }
                codexSkipProcess = link.processID
                codexSkipThrough = link.offset
                codexRegisterHandler(thread)
                if link.running { isRunning = true }
                codexAlive = true
            } else {
                record.codexHost = nil
            }
        }

        if let link = record.geminiHost {
            if ids.contains(link.processID) {
                if let state = link.gemini {
                    geminiSessionReady = state.sessionReady
                    geminiTextItem = state.textItem
                    geminiThoughtItem = state.thoughtItem
                    geminiTextItems = state.textItems
                    geminiToolItems = state.toolItems
                    if record.backend == .gemini { claudePlanItem = state.planItem }
                    geminiStopRequested = state.stopRequested
                    geminiPromptRequestID = state.promptRequestID
                    geminiQueue = restoredQueuedEntries(savedIDs: state.queuedItemIDs)
                }
                let process = makeGeminiProcess()
                geminiProcess = process
                if link.running { isRunning = true }
                do {
                    try process.attach(id: link.processID, from: link.offset)
                    geminiToolsFingerprint = ToolScopes.fingerprint(for: self)
                    geminiSecretsFingerprint = SecretVault.shared.fingerprint(for: self)
                    geminiAlive = true
                    // A turn that was running when the service restarted is watched too.
                    if link.running && isRunning { geminiLastActivity = Date(); geminiWatchQuiet() }
                } catch {
                    geminiProcess = nil
                    isRunning = false
                }
            }
            if !geminiAlive { record.geminiHost = nil }
        }

        let alive: Bool
        switch record.backend {
        case .claude: alive = claudeAlive
        case .codex: alive = codexAlive
        case .gemini: alive = geminiAlive
        }
        if !alive { settleInterruptedWork() }
        if codexAlive {
            for item in record.items {
                guard let question = item.asyncQuestion, question.state == .sending else { continue }
                Task { await reconcileAsyncAnswer(item.id, question: question) }
            }
        }
        if codexAlive, record.backend == .codex, isRunning, codexTurnID == nil {
            Task { try? await codexReconcileMissingTurn() }
        }
    }

    /// What a run that can't be continued left behind: requests nobody can answer anymore,
    /// tools that never finished, and text that was still streaming.
    /// Returns true if any item or background task was actually modified.
    @discardableResult
    func settleInterruptedWork() -> Bool {
        guard ensureHistory() else { return false }
        var changed = false
        // Nothing of the agent is left to report on them.
        if !(record.backgroundTasks ?? []).isEmpty {
            record.backgroundTasks = nil
            changed = true
        }
        for index in record.items.indices {
            if let state = record.items[index].asyncQuestion?.state, state == .open || state == .sending {
                record.items[index].asyncQuestion?.state = state == .open ? .ended : .uncertain
                changed = true
            }
            if record.items[index].approvalState == .pending && !record.items[index].isChatterboxApproval {
                record.items[index].approvalState = .expired
                changed = true
            }
            if record.items[index].kind == .tool, record.items[index].toolState == .running {
                record.items[index].toolState = .failed
                changed = true
            }
            if record.items[index].phase == .streaming {
                record.items[index].phase = .final
                changed = true
            }
        }
        return changed
    }
}
