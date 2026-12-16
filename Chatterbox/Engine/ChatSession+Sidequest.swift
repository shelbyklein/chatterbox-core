import Foundation

/// Sidequests: hand a task from a chat to another agent (by default Claude ↔ Codex; Gemini
/// hands to Claude; `sidequest --agent` picks one). The sidequest is a
/// Sidechat on that agent, caught up on the chat it came from; when its turn finishes, its
/// final reply goes back to that chat, whose agent carries on from it. The background service
/// runs both ends, so the return happens even with the app closed.
extension ChatSession {
    var isSidequest: Bool { record.sidequestOf != nil }

    /// A sidequest from `parent` on `backend`, under `anchor` like any Sidechat of it.
    static func sidequestRecord(of parent: ChatSession, anchor: ChatSession, number: Int, backend: Backend, task: String) -> ConversationRecord {
        var record = sidechatRecord(of: parent, anchor: anchor, number: number)
        record.title = "Sidequest \u{00B7} " + (task.count > 40 ? String(task.prefix(39)) + "\u{2026}" : task)
        record.activeBackend = backend
        record.sidequestOf = parent.id
        record.sidequestTask = task
        // Sidequests inherit the parent's write-capable permissions (unlike read-only Sidechats).
        record.claudeMode = parent.record.claudeMode
        record.claudeCanEdit = parent.record.claudeCanEdit
        if let parentCodex = parent.record.codex {
            record.codex?.mode = parentCodex.mode
            record.codex?.canEdit = parentCodex.canEdit
        }
        if let parentGemini = parent.record.gemini {
            record.gemini?.mode = parentGemini.mode
        }
        if backend == .codex, record.codex == nil {
            let defaults = AppPreferences.defaults
            record.codex = CodexSettings(folder: parent.workingFolder, canEdit: false, mode: PermissionModes.defaultCodex)
            record.codex?.model = defaults.string(forKey: "codexDefaultModel").flatMap { $0.isEmpty ? nil : $0 }
            record.codex?.effort = defaults.string(forKey: "codexDefaultEffort").flatMap { $0.isEmpty ? nil : $0 }
        }
        // A sidequest may write in its folder; its instructions say when to leave files alone.
        // Settings that already allow more stay as they are.
        if backend == .codex, ["readOnly", nil].contains(record.codex?.mode ?? (record.codex?.canEdit == true ? "ask" : "readOnly")) {
            record.codex?.mode = "ask"
        }
        record.codex?.canEdit = true
        if backend == .claude, ["default", "plan"].contains(record.claudeModeID) { record.claudeMode = "acceptEdits" }
        if backend == .gemini {
            if record.gemini == nil { record.gemini = GeminiSettings.newChat() }
            // Its own agy session, not the parent's.
            record.gemini?.sessionId = nil
            if ["default", "plan"].contains(record.gemini?.mode ?? "") { record.gemini?.mode = "accept-edits" }
        }
        record.prepareParentContext(from: parent)
        return record
    }

    var isPCErrand: Bool { record.pcErrand == true }

    /// A PC errand ("do that on the PC"): a sidequest that runs on Shelby-PC, on `backend`
    /// (the session's own agent unless asked). `files` are already on the PC, at these paths.
    static func pcErrandRecord(of parent: ChatSession, anchor: ChatSession, number: Int, backend: Backend, task: String,
                               files: [String]) -> ConversationRecord {
        let machine = RemoteMachine.pc
        let message = files.isEmpty ? task
            : task + "\n\nFiles sent from the Mac, now on \(machine.name):\n" + files.map { "- " + $0 }.joined(separator: "\n")
        var record = sidequestRecord(of: parent, anchor: anchor, number: number, backend: backend, task: message)
        record.title = "On \(machine.name) \u{00B7} " + (task.count > 40 ? String(task.prefix(39)) + "\u{2026}" : task)
        record.runOn = machine.id
        record.pcErrand = true
        record.pendingHandoff = Prompts.pcErrandStart(from: parent.record.backend.label, chat: parent.title, machine: machine.name,
                                                      transcript: record.parentContext?.text ?? "")
        return record
    }

    /// Copies Mac files to the PC for an errand; returns their paths there.
    static func uploadForPCErrand(_ paths: [String]) async throws -> [String] {
        let machine = RemoteMachine.pc
        var uploaded: [String] = []
        for path in paths {
            let local = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: local.path) else { throw RuntimeFailure("No such file: \(path)") }
            let remote = machine.attachmentsRoot + #"\"# + UUID().uuidString.prefix(8).lowercased() + "-" + local.lastPathComponent
            try await RemoteLaunch.upload(local, to: remote, on: machine)
            uploaded.append(remote)
        }
        return uploaded
    }

    /// The agent an automation runs on: its own, else its preset's (older ones), else the
    /// project chat's.
    static func automationBackend(_ automation: ProjectAutomation, project: ChatSession) -> Backend {
        let preset = automation.preset.flatMap { id in ModelPresets.shared.presets.first { $0.id == id } }
        return automation.backend.flatMap(Backend.init(rawValue:)) ?? (automation.model == nil ? preset?.backend : nil) ?? project.record.backend
    }

    /// An automation's run: a sidequest of its project's chat on the automation's agent, told
    /// what it is rather than handed the chat's transcript.
    static func automationRunRecord(_ automation: ProjectAutomation, of project: ChatSession, number: Int, manual: Bool,
                                    agent: Companion.DeskAgent? = nil) -> ConversationRecord {
        var record = sidequestRecord(of: project, anchor: project, number: number, backend: automationBackend(automation, project: project),
                                     task: ProjectAutomations.message(for: automation, manual: manual, agent: agent))
        record.automationID = automation.id
        record.agentID = automation.agentID ?? agent?.id ?? project.record.agentID
        record.deskSourceCheck = automation.deskSourceCheck
        record.deskSourceCheckIncludeNew = automation.deskSourceCheckIncludeNew
        if automation.deskSourceCheck == true {
            record.sidequestTask = (record.sidequestTask ?? "") + "\n\nFor this check, submit the manifest with `desk ingest FILE --chat \(record.id.uuidString)`. This is the check's run ID, not a task or source ID."
        }
        record.title = "Automation \u{00B7} " + automation.title
        record.parentContext = nil
        record.pendingHandoff = Prompts.automationStart(title: automation.title, project: (automation.isGeneral || automation.isAgent) ? nil : project.projectName)
        return record
    }

    /// Once its record is in: the automation's model and effort (or its preset), then its task.
    func startAutomationRun(_ automation: ProjectAutomation, from project: ChatSession) {
        if automation.backend == nil, automation.model == nil,
           let preset = automation.preset.flatMap({ id in ModelPresets.shared.presets.first { $0.id == id } }) {
            ModelPresets.shared.apply(preset, to: self)
        }
        switch record.backend {
        case .codex:
            if let model = automation.model { setCodexModel(model.isEmpty ? nil : model) }
            if let effort = automation.effort { setCodexEffort(effort.isEmpty ? nil : effort) }
        case .claude:
            if let model = automation.model { setModel(model) }
            if let effort = automation.effort { setEffort(effort) }
        case .gemini:
            if let model = automation.model, !model.isEmpty { setGeminiModel(model) }
            if let effort = automation.effort { setGeminiEffort(effort) }
        }
        beginSidequest(from: project, label: "Automation \u{201C}\(automation.title)\u{201D}")
        if let index = record.items.lastIndex(where: { $0.kind == .user }) {
            record.items[index].automatic = true
            record.items[index].detail = "Automation \u{00B7} \(automation.title)"
        }
        onChange?(self)
    }

    /// Sends the task once the sidequest exists, and marks it in the chat it came from.
    /// `label` names an automation run in place of the task.
    func beginSidequest(from parent: ChatSession, label: String? = nil) {
        guard let task = record.sidequestTask else { return }
        ensureHistory()
        parent.ensureHistory()
        send(task)
        let text = isPCErrand
            ? "Sent to \(RemoteMachine.pc.name): \u{201C}\(title.components(separatedBy: " \u{00B7} ").dropFirst().joined(separator: " \u{00B7} "))\u{201D}. Its answer and files come back here when it's done."
            : label.map { "\($0) is running as a sidequest with \(record.backend.label). Its report comes back here when it's done." }
                ?? "Sent \(record.backend.label) on a sidequest: \u{201C}\(task)\u{201D}. Its answer comes back here when it's done."
        parent.record.items.append(DisplayItem(kind: .notice, text: text, sidequest: id))
        parent.onChange?(parent)
    }

    /// The sidequest's newest final reply, if it hasn't gone back yet.
    var unreturnedSidequestReply: DisplayItem? {
        guard isSidequest, let reply = items.last(where: { $0.kind == .assistant && $0.phase == .final }),
              reply.id != record.sidequestReturned else { return nil }
        return reply
    }

    /// After a sidequest's turn: its finished answer goes back by itself and the sidequest
    /// archives itself (Shelby, November 23); a message sent to it brings it back. Continued,
    /// later answers wait for Send Back, so refining doesn't restart the other chat each time.
    func sidequestTurnEnded(parent: ChatSession?) {
        guard let parent, record.sidequestReturned == nil, !isWaitingOnYou, unreturnedSidequestReply != nil else { return }
        // A PC errand's files are copied to the Mac first, so its answer can name them.
        if isPCErrand {
            let since = record.turnStartedAt
            Task { @MainActor in
                await mirrorPCWorkspaceNow(changedSince: since)
                guard record.sidequestReturned == nil else { return }
                returnSidequest(to: parent)
            }
            return
        }
        returnSidequest(to: parent)
    }

    /// Sends the newest reply back to `parent`, which carries on from it.
    func returnSidequest(to parent: ChatSession) {
        ensureHistory()
        parent.ensureHistory()
        guard let reply = unreturnedSidequestReply else { return }
        if record.deskSourceCheck == true {
            // A final paragraph alone is not successful intake. Partial/failed runs remain
            // available for retry and never start a second agent in the reporting chat.
            guard RuntimeHooks.sourceCheckComplete(id), !isWaitingOnYou else { return }
            record.sidequestReturned = reply.id
            setArchived(true)
            onChange?(self)
            return
        }
        if let agentID = record.agentID, record.automationID != nil {
            // Agent automation runs stay quiet when nothing changed and post a concise
            // notice (never waking a second AI turn) when Desk cards were added or updated.
            let summary = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let deskChanged = RuntimeHooks.agentRunEnded(agentID, id, summary)
            let looksQuiet = summary.isEmpty
                || summary.lowercased() == "no changes"
                || summary.lowercased() == "no changes."
                || summary.lowercased().hasPrefix("no changes")
            record.sidequestReturned = reply.id
            if deskChanged || !looksQuiet {
                let note = "\(title): \(summary.isEmpty ? "Updated the Desk." : summary)"
                parent.record.items.append(DisplayItem(kind: .notice, text: note, sidequest: id))
                parent.onChange?(parent)
            }
            setArchived(true)
            onChange?(self)
            return
        }
        record.sidequestReturned = reply.id
        let automation = record.automationID != nil
        let task = record.sidequestTask ?? title
        let text = automation ? Prompts.automationResult(title: title, reply: reply.text)
            : isPCErrand ? Prompts.pcErrandResult(machine: RemoteMachine.pc.name, task: task.components(separatedBy: "\n\nFiles sent").first ?? task,
                                                  reply: macPaths(reply.text))
            : Prompts.sidequestResult(from: record.backend, task: task, reply: reply.text)
        let detail = automation ? "\(title) reported back"
            : isPCErrand ? "Back from \(RemoteMachine.pc.name)" : "\(record.backend.label) is back from its sidequest"
        // Into a work thread while the Mac is overloaded, its next turn waits (ChatSession+Pressure).
        parent.sendAutomatic(.init(text: text, automatic: true, detail: detail, sidequest: id))
        parent.onChange?(parent)
        // Done with: it leaves the sidebar by itself. Sending it a message brings it back.
        notice("Sent back to \u{201C}\(parent.title)\u{201D}. This \(automation ? "run" : "sidequest") is archived; send it a message to carry on.")
        setArchived(true)
        onChange?(self)
    }
}

extension ConversationRecord {
    /// An automation run from before runs were sidequests (a Sidechat of its project's chat)
    /// becomes one: it shows in that chat's card, and its next finished answer goes back and
    /// archives it. Returns whether it changed.
    mutating func adoptAsSidequestIfAutomationRun() -> Bool {
        guard automationID != nil, sidequestOf == nil, let parent = sidechatOf else { return false }
        sidequestOf = parent
        sidequestTask = title
        return true
    }
}

/// Messages between sessions (`tell`, RuntimeServer "tell"): one session's agent hands
/// another information. The receiving agent hears it as a <session_message> and picks it up.
extension ChatSession {
    static let tellLimitPerTurn = 3
    /// Desk Agents pull updates across multiple projects in one sweep, so they may delegate
    /// to more threads per turn while still bounding runaway loops.
    static let agentTellLimitPerTurn = 12
    /// How far a message may travel: 1 a message, 2 its reply. A reply can't be answered.
    static let tellMaxHops = 2

    /// The user row that started the current turn (one still queued behind it hasn't yet).
    private var turnStart: DisplayItem? { record.items.last { $0.kind == .user && $0.queued != true } }

    /// The hops of the message that started this session's current turn: 0 when the user (or
    /// anything other than a session message) started it.
    var turnMessageHops: Int {
        guard let row = turnStart, row.automatic == true,
              row.text.hasPrefix("<session_message "),
              let range = row.text.range(of: #"hops="(\d+)""#, options: .regularExpression),
              let hops = Int(row.text[range].filter(\.isNumber)) else { return 0 }
        return hops
    }

    /// Hands `text` to `target`. Throws a readable reason when it can't: the same session,
    /// archived, empty, too long, a reply to a reply, out of scope for a Desk Agent, or too many this turn.
    func tell(_ target: ChatSession, _ text: String, reopen: Bool = false) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard target.id != id else { throw RuntimeFailure("That's this session.") }
        guard target.record.archivedAt == nil || reopen else { throw RuntimeFailure("\u{201C}\(target.title)\u{201D} is archived. Use tell --reopen to resume it.") }
        guard !text.isEmpty else { throw RuntimeFailure("The message is empty.") }
        guard text.count <= 20_000 else { throw RuntimeFailure("The message is too long (20,000 characters at most); put the rest in a file and name its path.") }
        let hops = turnMessageHops + 1
        guard hops <= Self.tellMaxHops else {
            throw RuntimeFailure("This turn started from a reply another session sent; it can't be answered with another message. Tell the user instead.")
        }
        let limit = record.agentID != nil ? Self.agentTellLimitPerTurn : Self.tellLimitPerTurn
        let turn = turnStart?.id
        if tellsThisTurn.turn != turn { tellsThisTurn = (turn, 0) }
        guard tellsThisTurn.count < limit else {
            throw RuntimeFailure("That's \(limit) messages to other sessions this turn, the most one turn may send.")
        }
        let agentSender = try record.agentID.flatMap { try RuntimeHooks.agentTell($0, target) }
        if record.agentID != nil && agentSender == nil { throw RuntimeFailure("Unknown agent.") }
        if target.record.archivedAt != nil { target.setArchived(false) }
        let senderTitle = agentSender?.name ?? title
        let senderID = agentSender?.sessionID ?? id
        tellsThisTurn.count += 1
        target.sendAutomatic(.init(text: Prompts.sessionMessage(from: senderTitle, id: senderID, hops: hops, text: text),
                                   automatic: true, detail: "From \u{201C}\(senderTitle)\u{201D}"))
        target.onChange?(target)
    }
}
