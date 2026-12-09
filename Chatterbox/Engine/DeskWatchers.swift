import Foundation
import SQLite3

/// Where each watcher left off, and what it last saw of each task, so a change is reported
/// once. `Desk/checkpoints.json`; only advanced after a complete, successful check.
struct DeskCheckpoints: Codable, Equatable {
    struct TaskSnapshot: Codable, Equatable {
        var name: String
        var status: String
        var priority: String?
        var due: String?
        var descriptionHash: Int
    }
    /// ClickUp: tasks updated after this (milliseconds since 1970, ClickUp's unit).
    var clickupUpdatedAfter: Int64?
    var clickupTasks: [String: TaskSnapshot] = [:]
    /// Apple Mail: messages received after this ROWID in Mail's index.
    var mailAfterRow: Int64?
    /// When each watcher last finished a check, and its problem if the last one failed.
    var lastChecked: [String: Date] = [:]
    var problems: [String: String] = [:]
    /// Outlook's scheduled checks: the last time slot queued ("2026-11-24 12").
    var mailSweepSlot: String?

    static var file: URL { RuntimePaths.data.appendingPathComponent("Desk/checkpoints.json") }
    static func load(_ file: URL = Self.file) -> DeskCheckpoints {
        (try? Data(contentsOf: file)).flatMap { try? Companion.decoder.decode(DeskCheckpoints.self, from: $0) } ?? DeskCheckpoints()
    }
    func save(_ file: URL = Self.file) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Companion.encoder.encode(self).write(to: file, options: .atomic)
    }
}

/// ClickUp, every few minutes, through its API with the `CLICKUP_API` secret (no AI): tasks
/// assigned to Shelby in the USA Archery workspace updated since the checkpoint, and new
/// comments on them from anyone else. Each real change becomes an inbox event.
@MainActor
final class ClickUpWatcher {
    static let shared = ClickUpWatcher()
    static let workspace = "9014281602"
    static let me = 57216908
    static var interval: TimeInterval = 180

    /// The API's base address; tests point it at a fake server.
    var base = URL(string: "https://api.clickup.com/api/v2")!
    var token: () -> String? = { SecretVault.shared.value(forVariable: "CLICKUP_API") }
    var checkpointsFile = DeskCheckpoints.file
    var inbox: DeskInbox { DeskInbox.shared }
    private(set) var checking = false
    private var timer: Timer?
    /// After a failure the wait doubles (to 30 minutes), and resets on success.
    private var backoff: TimeInterval = 0

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            MainActor.assumeIsolated { ClickUpWatcher.shared.checkIfDue() }
        }
        Task { await check() }
    }
    func stop() { timer?.invalidate(); timer = nil }

    private var lastAttempt: Date?
    func checkIfDue() {
        let wait = max(Self.interval, backoff)
        if lastAttempt.map({ Date().timeIntervalSince($0) >= wait }) ?? true { Task { await check() } }
    }

    /// One check. Returns the number of events added.
    @discardableResult
    func check(now: Date = Date()) async -> Int {
        guard !checking else { return 0 }
        checking = true
        lastAttempt = now
        defer { checking = false }
        var points = DeskCheckpoints.load(checkpointsFile)
        do {
            guard let token = token(), !token.isEmpty else { throw RuntimeFailure("No ClickUp key: add CLICKUP_API in Settings → Secrets.") }
            let first = points.clickupUpdatedAfter == nil
            let since = points.clickupUpdatedAfter ?? Int64(now.timeIntervalSince1970 * 1000)
            var tasks: [JSON] = []
            var page = 0
            while true {
                let reply = try await get("team/\(Self.workspace)/task", token: token, query: [
                    "assignees[]": "\(Self.me)", "date_updated_gt": "\(since)", "subtasks": "true",
                    "include_closed": "true", "order_by": "updated", "page": "\(page)"])
                tasks += reply["tasks"]?.array ?? []
                if reply["last_page"]?.bool != false || page >= 20 { break }
                page += 1
            }
            var added: [DeskEvent] = []
            var newest = since
            for task in tasks {
                guard let id = task["id"]?.string else { continue }
                let updated = Self.ms(task["date_updated"]) ?? since
                newest = max(newest, updated)
                let snapshot = Self.snapshot(task)
                let previous = points.clickupTasks[id]
                points.clickupTasks[id] = snapshot
                let created = Self.ms(task["date_created"]) ?? 0
                let link = task["url"]?.string
                if previous == nil, created > since {
                    added.append(DeskEvent(source: "clickup", sourceEventID: "task:\(id)", kind: "task.new",
                                           title: snapshot.name, detail: Self.describe(task), link: link))
                } else if let previous, previous != snapshot {
                    added.append(DeskEvent(source: "clickup", sourceEventID: "task:\(id):\(updated)", kind: "task.updated",
                                           title: snapshot.name, detail: Self.changes(from: previous, to: snapshot) + "\n" + Self.describe(task), link: link))
                }
                // New comments from anyone but Shelby (a comment moves the task's update time).
                guard !first else { continue }
                let comments = try await get("task/\(id)/comment", token: token)["comments"]?.array ?? []
                for comment in comments {
                    guard let cid = comment["id"]?.string, let date = Self.ms(comment["date"]), date > since,
                          comment["user"]?["id"]?.int != Self.me else { continue }
                    let who = comment["user"]?["username"]?.string ?? "Someone"
                    let text = String((comment["comment_text"]?.string ?? "").prefix(1500))
                    added.append(DeskEvent(source: "clickup", sourceEventID: "comment:\(cid)", kind: "comment.new",
                                           title: "\(who) on \u{201C}\(snapshot.name)\u{201D}", detail: text, link: link))
                }
            }
            // The first check only learns where things stand: nothing floods in.
            if first { added = [] }
            points.clickupUpdatedAfter = newest
            points.lastChecked["clickup"] = now
            points.problems["clickup"] = nil
            points.save(checkpointsFile)
            backoff = 0
            return added.filter { inbox.add($0) }.count
        } catch {
            backoff = min(1800, max(Self.interval * 2, backoff * 2))
            points.problems["clickup"] = error.localizedDescription
            points.save(checkpointsFile)
            RuntimeHooks.note("ClickUp check failed: \(error.localizedDescription)")
            return 0
        }
    }

    private func get(_ path: String, token: String, query: [String: String] = [:]) async throws -> JSON {
        var parts = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: parts.url!, timeoutInterval: 30)
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 { throw RuntimeFailure("ClickUp asked to slow down (rate limit).") }
        if status == 401 { throw RuntimeFailure("ClickUp refused the key (401): update CLICKUP_API in Settings → Secrets.") }
        guard (200..<300).contains(status) else { throw RuntimeFailure("ClickUp answered \(status).") }
        return try JSON.parse(data)
    }

    static func snapshot(_ task: JSON) -> DeskCheckpoints.TaskSnapshot {
        .init(name: task["name"]?.string ?? "Untitled task", status: task["status"]?["status"]?.string ?? "",
              priority: task["priority"]?["priority"]?.string, due: task["due_date"]?.string,
              descriptionHash: stableHash(task["text_content"]?.string ?? ""))
    }

    /// The same number for the same text in every launch (Swift's hashValue changes per run).
    static func stableHash(_ text: String) -> Int {
        var hash: UInt64 = 5381
        for byte in text.utf8 { hash = (hash &* 33) ^ UInt64(byte) }
        return Int(truncatingIfNeeded: hash)
    }

    /// ClickUp sends times as strings of milliseconds (sometimes as numbers).
    static func ms(_ value: JSON?) -> Int64? { value?.string.flatMap { Int64($0) } ?? value?.int.map(Int64.init) }

    static func changes(from old: DeskCheckpoints.TaskSnapshot, to new: DeskCheckpoints.TaskSnapshot) -> String {
        var parts: [String] = []
        if old.status != new.status { parts.append("status \(old.status) → \(new.status)") }
        if old.priority != new.priority { parts.append("priority \(old.priority ?? "none") → \(new.priority ?? "none")") }
        if old.due != new.due { parts.append("due date changed") }
        if old.name != new.name { parts.append("renamed from \u{201C}\(old.name)\u{201D}") }
        if old.descriptionHash != new.descriptionHash { parts.append("description edited") }
        return "Changed: " + (parts.isEmpty ? "details" : parts.joined(separator: ", "))
    }

    static func describe(_ task: JSON) -> String {
        var lines = ["Status: \(task["status"]?["status"]?.string ?? "?")"]
        if let priority = task["priority"]?["priority"]?.string { lines.append("Priority: \(priority)") }
        if let due = ms(task["due_date"]) {
            lines.append("Due: " + Date(timeIntervalSince1970: Double(due) / 1000).formatted(date: .abbreviated, time: .omitted))
        }
        if let list = task["list"]?["name"]?.string { lines.append("List: \(list)") }
        if let id = task["id"]?.string { lines.append("ClickUp task id: \(id)") }
        let text = (task["text_content"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { lines.append("Description: " + String(text.prefix(1500))) }
        return lines.joined(separator: "\n")
    }
}

/// USA Archery mail, through Apple Mail (plans/always-on-desk.md T4): the account is added to
/// Mail, which syncs it; every minute this reads Mail's own index **read-only** for that
/// account's Inbox and turns each new message into an event. No AI, nothing in Mail changes.
/// Mail only syncs while it runs, so it's kept open, hidden.
@MainActor
final class MailWatcher {
    static let shared = MailWatcher()
    static var interval: TimeInterval = 60

    /// The address's domain that picks the account (Settings can change it).
    var domain: () -> String = { AppPreferences.defaults.string(forKey: "deskMailDomain").flatMap { $0.isEmpty ? nil : $0 } ?? "usarchery.org" }
    var indexFile = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Mail/V10/MailData/Envelope Index")
    var accountsFile = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Accounts/Accounts4.sqlite")
    var checkpointsFile = DeskCheckpoints.file
    var keepMailOpen = true
    var inbox: DeskInbox { DeskInbox.shared }
    private var timer: Timer?
    private var checking = false

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { _ in
            MainActor.assumeIsolated { Task { await MailWatcher.shared.check() } }
        }
        Task { await check() }
    }
    func stop() { timer?.invalidate(); timer = nil }

    @discardableResult
    func check(now: Date = Date()) async -> Int {
        guard !checking else { return 0 }
        checking = true
        defer { checking = false }
        var points = DeskCheckpoints.load(checkpointsFile)
        do {
            let account: String
            do { account = try Self.accountID(domain: domain(), in: accountsFile) }
            catch {
                // No account in Apple Mail: Outlook is checked at set times instead.
                return sweepIfDue(now: now, points: &points)
            }
            if keepMailOpen { Self.keepMailRunning() }
            let index = indexFile, after = points.mailAfterRow
            let rows = try await Task.detached { try Self.messages(in: index, account: account, after: after ?? 0, latestOnly: after == nil) }.value
            var added = 0
            if after != nil {
                for row in rows {
                    let event = DeskEvent(source: "mail", sourceEventID: "mail:\(row.messageID)", kind: "email.new",
                                          title: row.subject.isEmpty ? "(no subject)" : row.subject,
                                          detail: "From: \(row.from)\nReceived: \(row.received.formatted(date: .abbreviated, time: .shortened))\n\(row.summary)")
                    if inbox.add(event) { added += 1 }
                }
            }
            points.mailAfterRow = max(after ?? 0, rows.map(\.row).max() ?? 0)
            points.lastChecked["mail"] = now
            points.problems["mail"] = nil
            points.save(checkpointsFile)
            return added
        } catch {
            points.problems["mail"] = error.localizedDescription
            points.save(checkpointsFile)
            return 0
        }
    }

    /// Outlook without Apple Mail (Shelby, November 24: reading Outlook's window was blind
    /// whenever another folder showed, and started a run per email): at set times on weekdays
    /// (Settings' hours, 9, 12 and 3 by default) the Desk queues one Outlook check, which the
    /// Desk's run does with computer use in native Outlook, read-only, as the routine says.
    var sweepHours: () -> [Int] = {
        let saved = AppPreferences.defaults.string(forKey: "deskMailSweepHours") ?? ""
        let hours = saved.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { (0..<24).contains($0) }
        return hours.isEmpty ? [9, 12, 15] : hours.sorted()
    }

    /// The latest slot today at or before `now` (weekdays only), e.g. "2026-11-24 12".
    func dueSlot(_ now: Date) -> (key: String, hour: Int)? {
        let calendar = Calendar.current
        guard !calendar.isDateInWeekend(now) else { return nil }
        let hour = calendar.component(.hour, from: now)
        guard let slot = sweepHours().last(where: { $0 <= hour }) else { return nil }
        let day = now.formatted(.iso8601.year().month().day())
        return ("\(day) \(slot)", slot)
    }

    private func sweepIfDue(now: Date, points: inout DeskCheckpoints) -> Int {
        points.problems["mail"] = nil
        defer { points.save(checkpointsFile) }
        guard let slot = dueSlot(now), points.mailSweepSlot != slot.key else { return 0 }
        let since = points.lastChecked["mail"].map { "since " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "since the start of yesterday"
        let event = DeskEvent(source: "mail", sourceEventID: "sweep:\(slot.key)", kind: "email.check",
            title: "Check the USA Archery Outlook Inbox and Sent Items",
            detail: """
                Scheduled Outlook check (\(slot.hour > 12 ? slot.hour - 12 : slot.hour) \(slot.hour < 12 ? "a.m." : "p.m.")): read mail received \(since) in sklein@\(domain()), Focused and Other, and check Sent Items for replies Shelby sent \(since).
                Use computer use with native Outlook, read-only, as your standing rules say (don't send, move, flag or mark anything). Go back to Outlook's Inbox when done.
                Put each actionable request on the Desk as its own card (they're Suggested and wait for Shelby); update the source of cards you already have.
                Check every card currently in On hold (`onHold` in `desk list --json`, both Waiting for response and general On hold): if a received reply or a message Shelby sent in Sent Items resolves one, include it in `updates` with `"resume": true` and a short status (e.g. "Sent reply Dec 1" or "Mary replied") so it moves back to Review / To do. Skip newsletters, notifications, and don't add new cards from Shelby's own replies.
                """)
        points.mailSweepSlot = slot.key
        points.lastChecked["mail"] = now
        return inbox.add(event) ? 1 : 0
    }

    struct Row { var row: Int64; var messageID: Int64; var from: String; var subject: String; var summary: String; var received: Date }

    /// Mail's account id for the address at `domain` (Mail's index names mailboxes by it).
    nonisolated static func accountID(domain: String, in accounts: URL) throws -> String {
        let rows = try query(accounts, "SELECT ZIDENTIFIER, ZUSERNAME FROM ZACCOUNT WHERE ZUSERNAME LIKE ?", ["%@" + domain]) { stmt in
            (column(stmt, 0), column(stmt, 1))
        }
        guard let id = rows.first?.0, !id.isEmpty else {
            throw RuntimeFailure("Add your \(domain) account to Apple Mail (Mail → Settings → Accounts), or the Desk checks Outlook at set times.")
        }
        return id
    }

    /// Inbox messages after `after` (Mail's ROWID), oldest first; with `latestOnly`, just the
    /// newest row, to learn where things stand.
    nonisolated static func messages(in index: URL, account: String, after: Int64, latestOnly: Bool) throws -> [Row] {
        let sql = """
            SELECT m.ROWID, m.message_id, COALESCE(a.comment, ''), COALESCE(a.address, ''), COALESCE(s.subject, ''),
                   COALESCE(sm.summary, ''), m.date_received
            FROM messages m JOIN mailboxes b ON m.mailbox = b.ROWID
            LEFT JOIN addresses a ON m.sender = a.ROWID LEFT JOIN subjects s ON m.subject = s.ROWID
            LEFT JOIN summaries sm ON m.summary = sm.ROWID
            WHERE (b.url = ? OR b.url = ?) AND m.ROWID > ? AND m.deleted = 0
            ORDER BY m.ROWID \(latestOnly ? "DESC LIMIT 1" : "ASC LIMIT 200")
            """
        return try query(index, sql, ["ews://\(account)/Inbox", "imap://\(account)/INBOX", after]) { stmt in
            let name = column(stmt, 2), address = column(stmt, 3)
            return Row(row: sqlite3_column_int64(stmt, 0), messageID: sqlite3_column_int64(stmt, 1),
                       from: name.isEmpty ? address : "\(name) <\(address)>", subject: column(stmt, 4),
                       summary: String(column(stmt, 5).prefix(1500)),
                       received: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 6))))
        }
    }

    /// Mail syncs only while it runs: open it hidden, in the background, when it isn't.
    static func keepMailRunning() {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        check.arguments = ["-x", "Mail"]
        check.standardOutput = FileHandle.nullDevice
        guard (try? check.run()) != nil else { return }
        check.waitUntilExit()
        guard check.terminationStatus != 0 else { return }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", "-j", "-a", "Mail"]
        try? open.run()
        RuntimeHooks.note("Opened Apple Mail hidden, so the Desk sees new USA Archery mail")
    }

    private nonisolated static func column(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
    }

    /// One read-only query (Mail and the accounts database are only ever read).
    private nonisolated static func query<T>(_ file: URL, _ sql: String, _ arguments: [Any], row: (OpaquePointer?) -> T) throws -> [T] {
        var db: OpaquePointer?
        let uri = "file:" + (file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path) + "?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw RuntimeFailure("Couldn't read \(file.lastPathComponent). Chatterbox may need Full Disk Access (System Settings → Privacy & Security).")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw RuntimeFailure("Mail's index changed shape: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in arguments.enumerated() {
            if let text = value as? String { sqlite3_bind_text(stmt, Int32(i + 1), text, -1, transient) }
            else if let number = value as? Int64 { sqlite3_bind_int64(stmt, Int32(i + 1), number) }
        }
        var rows: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(row(stmt)) }
        return rows
    }
}

// MARK: - Per-Agent Watchers (Agent Browser Email, Apple Mail, Smart Filtering)

/// Persistent checkpoint state for per-Agent watchers (`Desk/agent-watcher-checkpoints.json`).
struct AgentWatcherCheckpoints: Codable, Equatable {
    struct WatcherState: Codable, Equatable {
        var seeded: Bool = false
        var seenIDs: [String] = []
        var mailAfterRow: Int64? = nil
        var tabID: String? = nil
        var lastCheckedAt: Date? = nil
        var lastTriggeredAt: Date? = nil
        var lastProblem: String? = nil
    }

    var watchers: [String: WatcherState] = [:]

    static var file: URL { RuntimePaths.data.appendingPathComponent("Desk/agent-watcher-checkpoints.json") }

    static func load(_ file: URL = Self.file) -> AgentWatcherCheckpoints {
        (try? Data(contentsOf: file)).flatMap { try? Companion.decoder.decode(AgentWatcherCheckpoints.self, from: $0) }
            ?? AgentWatcherCheckpoints()
    }

    func save(_ file: URL = Self.file) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Companion.encoder.encode(self).write(to: file, options: .atomic)
    }

    mutating func recordSeen(_ ids: [String], for watcherID: UUID, limit: Int = 500) {
        let key = watcherID.uuidString
        var state = watchers[key] ?? WatcherState()
        var existing = Set(state.seenIDs)
        for id in ids where !id.isEmpty && existing.insert(id).inserted {
            state.seenIDs.append(id)
        }
        if state.seenIDs.count > limit {
            state.seenIDs = Array(state.seenIDs.suffix(limit))
        }
        watchers[key] = state
    }
}

/// One normalized item discovered by a per-Agent watcher.
struct AgentWatchedItem: Codable, Equatable, Sendable {
    var id: String
    var source: String
    var sender: String
    var senderEmail: String
    var subject: String
    var preview: String
    var timestamp: String
    var unread: Bool
    var link: String? = nil

    var displaySender: String {
        let s = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = senderEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty && !e.isEmpty && !s.localizedCaseInsensitiveContains(e) {
            return "\(s) <\(e)>"
        }
        return !s.isEmpty ? s : (e.isEmpty ? "Unknown sender" : e)
    }
}

/// Pure, unit-testable scheduling, deterministic smart-filtering, and prompt-building rules
/// for per-Agent watchers.
enum AgentWatcherFilter {
    private static let automatedSenderTokens: [String] = [
        "noreply", "no-reply", "no_reply", "donotreply", "do-not-reply",
        "mailer-daemon", "postmaster@", "notifications@", "notification@",
        "newsletter@", "newsletters@", "marketing@", "promo@", "promotions@",
        "digest@", "bounce@", "bounces@", "automated@", "calendar-notification@",
        "drive-shares-dm-noreply", "comments-noreply@", "messages-noreply@",
    ]

    private static let automatedSubjectTokens: [String] = [
        "accepted:", "declined:", "tentative:", "canceled:", "cancelled:",
        "automatic reply:", "auto-reply:", "out of office:", "undeliverable:",
        "delivery status notification", "your verification code", "one-time passcode",
        "security alert", "new sign-in", "sign-in verification", "weekly digest",
        "daily digest", "order confirmation", "payment receipt", "your receipt from",
    ]

    private static let newsletterPreviewTokens: [String] = [
        "unsubscribe", "view in browser", "view this email in your browser",
        "manage your email preferences", "update your preferences",
        "you are receiving this email because", "opt out of future emails",
    ]

    static func isWithinActiveWindow(
        _ watcher: Companion.DeskAgentWatcher,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        if watcher.weekdaysOnly && calendar.isDateInWeekend(now) { return false }
        if let start = watcher.activeStartHour, let end = watcher.activeEndHour, start != end {
            let hour = calendar.component(.hour, from: now)
            if start < end {
                return hour >= start && hour < end
            } else {
                return hour >= start || hour < end
            }
        }
        return true
    }

    static func isDue(
        _ watcher: Companion.DeskAgentWatcher,
        state: AgentWatcherCheckpoints.WatcherState?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard watcher.enabled else { return false }
        guard isWithinActiveWindow(watcher, now: now, calendar: calendar) else { return false }
        guard let last = state?.lastCheckedAt else { return true }
        let wait = TimeInterval(max(1, watcher.intervalMinutes) * 60)
        return now.timeIntervalSince(last) >= wait
    }

    static func isVIP(_ item: AgentWatchedItem, watcher: Companion.DeskAgentWatcher) -> Bool {
        let senderHay = "\(item.sender) \(item.senderEmail)".lowercased()
        for raw in watcher.vipSenders {
            let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !needle.isEmpty && senderHay.contains(needle) { return true }
        }
        return false
    }

    static func shouldKeep(_ item: AgentWatchedItem, watcher: Companion.DeskAgentWatcher) -> Bool {
        let senderHay = "\(item.sender) \(item.senderEmail)".lowercased()
        for raw in watcher.ignoreSenders {
            let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !needle.isEmpty && senderHay.contains(needle) { return false }
        }
        if watcher.unreadOnly && !item.unread { return false }
        if isVIP(item, watcher: watcher) { return true }

        let fullHay = "\(senderHay) \(item.subject) \(item.preview)".lowercased()
        let keywords = watcher.includeKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        if !keywords.isEmpty && !keywords.contains(where: { fullHay.contains($0) }) {
            return false
        }

        if watcher.smartFilter {
            if automatedSenderTokens.contains(where: { senderHay.contains($0) }) { return false }
            let subj = item.subject.lowercased()
            if automatedSubjectTokens.contains(where: { subj.contains($0) }) { return false }
            let prev = item.preview.lowercased()
            if newsletterPreviewTokens.contains(where: { prev.contains($0) }) { return false }
        }
        return true
    }

    static func isNoActionReply(_ raw: String) -> Bool {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`\"'[]*_."))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return cleaned == "no_action" || cleaned == "no action"
    }

    static func compactNoticeText(watcher: Companion.DeskAgentWatcher, items: [AgentWatchedItem]) -> String {
        if items.count == 1, let first = items.first {
            let who = first.sender.isEmpty ? first.senderEmail : first.sender
            let subj = first.subject.isEmpty ? "(no subject)" : first.subject
            return "\(watcher.name) · New email from \(who) — \(subj)"
        }
        return "\(watcher.name) · \(items.count) new emails"
    }

    static func buildAskPrompt(
        agent: Companion.DeskAgent,
        watcher: Companion.DeskAgentWatcher,
        items: [AgentWatchedItem]
    ) -> String {
        var lines: [String] = []
        lines.append("[Agent Watcher: \(watcher.name)] \(items.count) new \(items.count == 1 ? "email" : "emails") arrived for \(agent.name) (\(agent.scopeLabel)):")
        lines.append("")
        for (idx, item) in items.enumerated() {
            let vipTag = isVIP(item, watcher: watcher) ? " [VIP]" : ""
            lines.append("\(idx + 1). From: \(item.displaySender)\(vipTag)")
            lines.append("   Subject: \(item.subject.isEmpty ? "(no subject)" : item.subject)")
            if !item.timestamp.isEmpty { lines.append("   Time: \(item.timestamp)") }
            if !item.preview.isEmpty { lines.append("   Preview: \(String(item.preview.prefix(400)))") }
        }
        lines.append("")
        let customFilter = watcher.filterPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !customFilter.isEmpty {
            lines.append("Shelby's watcher parameters: \(customFilter)")
            lines.append("")
        }

        let hasVIP = items.contains { isVIP($0, watcher: watcher) }
        if watcher.mode == "quietTriage" {
            lines.append("""
                Quiet triage mode:
                - Check these against your memory (`projects.md`) and `desk list --mine --json`.
                - Skip newsletters, marketing, receipts, and FYI-only notifications.
                - If nothing is actionable, reply with ONLY `[NO_ACTION]`.
                - Otherwise update/add Desk cards or delegate to active threads as your standing instructions say, and give Shelby a brief 1-2 line update. Never send emails or act outbound without approval.
                """)
        } else {
            var rules = """
                How to respond to Shelby:
                """
            if watcher.smartFilter && !hasVIP {
                rules += "\n- Smart filter is ON: if ALL messages above are newsletters, marketing promos, automated notifications, receipts, or FYI-only mail that does NOT need Shelby's attention or decision, reply with ONLY `[NO_ACTION]` (nothing else) so this chat stays quiet."
            }
            rules += """
                \n- For any email that IS from a real person or looks actionable for \(agent.scopeLabel):
                  1. Briefly summarize who emailed and what they're asking (1-2 sentences each, noting any related project or Desk card from your memory if relevant).
                  2. Actively ask Shelby what she wants to do (end with a clear question).
                  3. Include a ```actions block with 2-4 specific, one-tap next-step buttons tailored to this email (for example: drafting a reply, reading the full thread in Agent Browser, updating an active project thread, adding a Desk task, or ignoring).
                  4. Do NOT send any emails, mark messages read/deleted, or perform outbound actions until Shelby tells you to.
                """
            lines.append(rules)
        }
        return lines.joined(separator: "\n")
    }
}

/// Zero-AI inbox scraper that connects briefly to Agent Browser's headless Chrome over local CDP
/// (using a dedicated quiet background tab so Shelby's Drafts/Compose tabs are never disturbed).
enum AgentBrowserEmailScraper {
    struct ScrapeResult: Decodable {
        var signedOut: Bool
        var url: String
        var messages: [AgentWatchedItem]
    }

    private struct StateFile: Decodable { var port: UInt16? }
    private struct RawTab: Decodable {
        var id: String
        var title: String
        var url: String
        var type: String?
        var webSocketDebuggerUrl: String?
    }
    private struct SiteRecord: Decodable { var url: String? }

    /// Extracts recent inbox rows from Outlook Web (`outlook.cloud.microsoft` / `outlook.office.com`
    /// / `outlook.live.com`) or Gmail (`mail.google.com`) read-only.
    static let inboxScrapeJS: String = #"""
    (function() {
      var href = (window.location.href || "");
      var lower = href.toLowerCase();
      var hasPassword = !!document.querySelector('input[type="password"]:not([disabled])');
      var isLoginURL = lower.indexOf("login.microsoftonline.com") !== -1
        || lower.indexOf("login.live.com") !== -1
        || lower.indexOf("accounts.google.com") !== -1
        || lower.indexOf("/login") !== -1
        || lower.indexOf("/signin") !== -1;

      function clean(s) {
        return (s || "").replace(/\s+/g, " ").trim();
      }

      var messages = [];
      var seen = Object.create(null);

      // 1. Outlook Web (outlook.cloud.microsoft / outlook.office.com / outlook.live.com)
      var outlookRows = document.querySelectorAll('[role="option"][data-convid], [data-convid][aria-label], [role="listbox"] [role="option"]');
      if (outlookRows.length > 0) {
        for (var i = 0; i < outlookRows.length && messages.length < 25; i++) {
          var row = outlookRows[i];
          var aria = clean(row.getAttribute("aria-label") || "");
          var convId = clean(row.getAttribute("data-convid") || row.id || "");
          var emailSpan = row.querySelector('span[title*="@"], [title*="@"]');
          var senderEmail = "";
          var senderName = "";
          if (emailSpan) {
            var titleAttr = clean(emailSpan.getAttribute("title") || "");
            if (titleAttr.indexOf("@") !== -1) senderEmail = titleAttr;
            senderName = clean(emailSpan.textContent || "");
          }
          var textParts = [];
          var spans = row.querySelectorAll("span");
          for (var s = 0; s < spans.length; s++) {
            var sp = spans[s];
            if (sp.children.length > 0) continue;
            var t = clean(sp.textContent || "");
            if (t && textParts.indexOf(t) === -1) textParts.push(t);
          }
          if (!senderName && textParts.length > 0) senderName = textParts[0];

          var subject = "";
          var preview = "";
          var time = "";
          // Outlook rows usually place sender, subject, time, preview in distinct text nodes.
          var filtered = textParts.filter(function(t) {
            return t !== senderName && t !== senderEmail && t.length > 1;
          });
          for (var k = 0; k < filtered.length; k++) {
            var part = filtered[k];
            if (!time && /^(\d{1,2}:\d{2}(\s?[AP]M)?|(Mon|Tue|Wed|Thu|Fri|Sat|Sun)\b|\d{1,2}\/\d{1,2})/i.test(part) && part.length <= 24) {
              time = part;
            } else if (!subject) {
              subject = part;
            } else if (!preview) {
              preview = part;
            }
          }
          if (!subject && aria) {
            subject = aria.slice(0, 140);
          }
          var unread = /^unread\b/i.test(aria)
            || /\bunread\b/i.test(aria.slice(0, 40))
            || !!row.querySelector('[aria-label*="Unread"], [title*="Mark as read"]');

          var id = convId || ("owa:" + senderName + "|" + subject + "|" + time);
          if (!id || seen[id]) continue;
          if (!senderName && !subject) continue;
          seen[id] = true;
          messages.push({
            id: id,
            source: "email",
            sender: senderName || senderEmail || "Unknown",
            senderEmail: senderEmail,
            subject: subject,
            preview: preview,
            timestamp: time,
            unread: unread,
            link: href
          });
        }
        return JSON.stringify({ signedOut: false, url: href, messages: messages });
      }

      // 2. Gmail (mail.google.com)
      var gmailRows = document.querySelectorAll("tr.zA");
      if (gmailRows.length > 0) {
        for (var g = 0; g < gmailRows.length && messages.length < 25; g++) {
          var tr = gmailRows[g];
          var unreadG = tr.classList.contains("zE");
          var senderEl = tr.querySelector("span[email]") || tr.querySelector(".yP, .zF");
          var senderG = clean(senderEl ? (senderEl.getAttribute("name") || senderEl.textContent) : "");
          var emailG = clean(senderEl ? (senderEl.getAttribute("email") || "") : "");
          var subjEl = tr.querySelector(".bog");
          var subjG = clean(subjEl ? subjEl.textContent : "");
          var prevEl = tr.querySelector(".y2");
          var prevG = clean(prevEl ? prevEl.textContent : "").replace(/^-\s*/, "");
          var timeEl = tr.querySelector(".xW span[title], .xW");
          var timeG = clean(timeEl ? (timeEl.getAttribute("title") || timeEl.textContent) : "");
          var idEl = tr.querySelector("[data-legacy-thread-id], [data-legacy-message-id]");
          var idG = clean((idEl && (idEl.getAttribute("data-legacy-message-id") || idEl.getAttribute("data-legacy-thread-id"))) || ("gmail:" + senderG + "|" + subjG + "|" + timeG));
          if (!idG || seen[idG]) continue;
          seen[idG] = true;
          messages.push({
            id: idG,
            source: "email",
            sender: senderG || emailG || "Unknown",
            senderEmail: emailG,
            subject: subjG,
            preview: prevG,
            timestamp: timeG,
            unread: unreadG,
            link: href
          });
        }
        return JSON.stringify({ signedOut: false, url: href, messages: messages });
      }

      return JSON.stringify({ signedOut: isLoginURL || hasPassword, url: href, messages: [] });
    })();
    """#

    private static var browserRoot: URL {
        if let dir = ProcessInfo.processInfo.environment["CHATTERBOX_BROWSER_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        if let dataDir = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"], !dataDir.isEmpty {
            return URL(fileURLWithPath: dataDir, isDirectory: true).appendingPathComponent("AgentBrowser", isDirectory: true)
        }
        return Flavor.current.agentBrowserDirectory
    }

    private static var activePort: UInt16 {
        if let env = ProcessInfo.processInfo.environment["CHATTERBOX_BROWSER_PORT"], let p = UInt16(env) { return p }
        let stateFile = browserRoot.appendingPathComponent("state.json")
        if let data = try? Data(contentsOf: stateFile),
           let parsed = try? JSONDecoder().decode(StateFile.self, from: data),
           let port = parsed.port {
            return port
        }
        return Flavor.current.agentBrowserPort
    }

    static func resolveURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "https://outlook.cloud.microsoft/mail/inbox" }
        if trimmed.contains("://") { return trimmed }
        let sitesFile = browserRoot.appendingPathComponent("sites.json")
        if let data = try? Data(contentsOf: sitesFile),
           let sites = try? JSONDecoder().decode([String: SiteRecord].self, from: data),
           let matched = sites[trimmed]?.url, !matched.isEmpty {
            return matched
        }
        if trimmed.contains(".") { return "https://\(trimmed)" }
        return "https://outlook.cloud.microsoft/mail/inbox"
    }

    static func poll(url rawURL: String, preferredTabID: String?) async throws -> (result: ScrapeResult, tabID: String) {
        let targetURL = resolveURL(rawURL)
        let targetHost = URL(string: targetURL)?.host?.lowercased() ?? ""
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = 6
        sessionCfg.timeoutIntervalForResource = 15
        let session = URLSession(configuration: sessionCfg)
        defer { session.invalidateAndCancel() }

        var tabs = await fetchTabs(session: session)
        if tabs == nil {
            // Headless Chrome isn't running yet: start it quietly on the target inbox URL.
            try await startHeadlessBrowser(url: targetURL)
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(700))
                if let loaded = await fetchTabs(session: session), !loaded.isEmpty {
                    tabs = loaded
                    break
                }
            }
        }
        guard var liveTabs = tabs else {
            throw RuntimeFailure("Agent Browser couldn't be reached. Open Agent Browser and try again.")
        }

        // Reuse the watcher's own tab if still alive and NOT being used for Drafts/Compose.
        func isSafeInboxTab(_ tab: RawTab) -> Bool {
            let u = tab.url.lowercased()
            if u.contains("/drafts") || u.contains("/compose") || u.contains("/sentitems") { return false }
            guard !targetHost.isEmpty else { return true }
            let h = URL(string: tab.url)?.host?.lowercased() ?? ""
            return h == targetHost
                || (targetHost.contains("outlook.") && h.contains("outlook."))
                || (targetHost.contains("mail.google.com") && h.contains("mail.google.com"))
        }

        var chosen: RawTab?
        if let preferredTabID, let match = liveTabs.first(where: { $0.id == preferredTabID && isSafeInboxTab($0) }) {
            chosen = match
        }
        if chosen == nil {
            chosen = liveTabs.first(where: { isSafeInboxTab($0) && ($0.url.lowercased().contains("/inbox") || $0.url.lowercased().contains("/mail")) })
        }

        var createdFreshTab = false
        if chosen == nil {
            if let created = await createTab(url: targetURL, session: session) {
                chosen = created
                createdFreshTab = true
            } else if let refreshed = await fetchTabs(session: session) {
                liveTabs = refreshed
                chosen = liveTabs.first(where: isSafeInboxTab)
            }
        }

        guard let tab = chosen, let wsStr = tab.webSocketDebuggerUrl, let wsURL = URL(string: wsStr) else {
            throw RuntimeFailure("Couldn't open \(targetURL) in Agent Browser.")
        }

        if createdFreshTab {
            // Give webmail SPA time to hydrate its inbox list on initial open.
            try? await Task.sleep(for: .seconds(5))
        }

        var scrape = try await evaluateScrape(wsURL: wsURL, session: session)
        if !scrape.signedOut && scrape.messages.isEmpty && createdFreshTab {
            try? await Task.sleep(for: .seconds(4))
            scrape = try await evaluateScrape(wsURL: wsURL, session: session)
        }
        return (scrape, tab.id)
    }

    private static func fetchTabs(session: URLSession) async -> [RawTab]? {
        guard let url = URL(string: "http://127.0.0.1:\(activePort)/json/list") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode([RawTab].self, from: data) else {
            return nil
        }
        return decoded.filter { ($0.type ?? "page") == "page" && $0.webSocketDebuggerUrl != nil }
    }

    private static func createTab(url targetURL: String, session: URLSession) async -> RawTab? {
        let encoded = targetURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? targetURL
        guard let endpoint = URL(string: "http://127.0.0.1:\(activePort)/json/new?\(encoded)") else { return nil }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "PUT"
        req.timeoutInterval = 4
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(RawTab.self, from: data)
    }

    private static func evaluateScrape(wsURL: URL, session: URLSession) async throws -> ScrapeResult {
        let ws = session.webSocketTask(with: wsURL)
        ws.maximumMessageSize = 8 * 1024 * 1024
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        let payload: [String: Any] = [
            "id": 1,
            "method": "Runtime.evaluate",
            "params": [
                "expression": inboxScrapeJS,
                "returnByValue": true,
                "awaitPromise": false,
            ],
        ]
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        try await ws.send(.string(String(decoding: reqData, as: UTF8.self)))

        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let msg = try await ws.receive()
            let raw: Data
            switch msg {
            case .string(let s): raw = Data(s.utf8)
            case .data(let d): raw = d
            @unknown default: continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  (obj["id"] as? Int) == 1 else { continue }
            if let err = obj["error"] as? [String: Any] {
                throw RuntimeFailure((err["message"] as? String) ?? "CDP Runtime.evaluate error")
            }
            guard let result = obj["result"] as? [String: Any],
                  let inner = result["result"] as? [String: Any],
                  let jsonText = inner["value"] as? String,
                  let decoded = try? JSONDecoder().decode(ScrapeResult.self, from: Data(jsonText.utf8)) else {
                throw RuntimeFailure("Couldn't read inbox rows from Agent Browser.")
            }
            return decoded
        }
        throw RuntimeFailure("Timed out reading inbox from Agent Browser.")
    }

    private static func bundledScriptURL() -> URL? {
        let fm = FileManager.default
        if let exe = Bundle.main.executableURL {
            let sibling = exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/bin/agent-browser")
            if fm.isExecutableFile(atPath: sibling.path) { return sibling }
        }
        if let res = Bundle.main.resourceURL?.appendingPathComponent("bin/agent-browser"), fm.isExecutableFile(atPath: res.path) {
            return res
        }
        let appRes = URL(fileURLWithPath: "/Applications/\(Flavor.current.appName).app/Contents/Resources/bin/agent-browser")
        if fm.isExecutableFile(atPath: appRes.path) { return appRes }
        let homeBin = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agent-browser")
        if fm.isExecutableFile(atPath: homeBin.path) { return homeBin }
        let cwdBin = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("bin/agent-browser")
        if fm.isExecutableFile(atPath: cwdBin.path) { return cwdBin }
        return nil
    }

    private static func startHeadlessBrowser(url targetURL: String) async throws {
        guard let script = bundledScriptURL() else {
            throw RuntimeFailure("Couldn't find bundled agent-browser script.")
        }
        let dataDir = Flavor.current.dataDirectory.path
        try await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = script
            proc.arguments = ["open", targetURL]
            var env = ProcessInfo.processInfo.environment
            if env["CHATTERBOX_DATA_DIR"] == nil { env["CHATTERBOX_DATA_DIR"] = dataDir }
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            proc.environment = env
            proc.standardOutput = Pipe()
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Exit code \(proc.terminationStatus)"
                throw RuntimeFailure(errText)
            }
        }.value
    }
}

/// Runs per-Agent background watchers (starting with Agent Browser email + Apple Mail) inside
/// `chatterboxd`, waking each Agent's chat to actively ask Shelby what to do when relevant new
/// items arrive and silently cleaning up `[NO_ACTION]` smart-filtered turns.
@MainActor
final class AgentWatcherEngine {
    static let shared = AgentWatcherEngine()

    struct ActiveTurn {
        var agentID: UUID
        var agentName: String
        var watcherID: UUID
        var watcherName: String
        var startIndex: Int
        var smartFilter: Bool
    }

    var checkpointsFile: URL = AgentWatcherCheckpoints.file
    var agentsLookup: () -> [Companion.DeskAgent] = { [] }
    var sessionLookup: ((UUID) -> ChatSession?)? = nil
    var pressureOverloaded: () -> Bool = { false }
    var onStatusChange: () -> Void = {}

    private var timer: Timer?
    private var checkingWatchers: Set<UUID> = []
    private var activeTurns: [UUID: ActiveTurn] = [:]

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            MainActor.assumeIsolated { AgentWatcherEngine.shared.tick() }
        }
        // Delay first automatic tick slightly so daemon startup & session resume finish first.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(15))
            self.tick()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func tick(now: Date = Date()) {
        guard !pressureOverloaded() else { return }
        let points = AgentWatcherCheckpoints.load(checkpointsFile)
        for agent in agentsLookup() where agent.enabled {
            for watcher in agent.watchers ?? [] where watcher.enabled {
                guard !checkingWatchers.contains(watcher.id) else { continue }
                let state = points.watchers[watcher.id.uuidString]
                if AgentWatcherFilter.isDue(watcher, state: state, now: now) {
                    Task { @MainActor in
                        await self.runWatcher(agent: agent, watcher: watcher, manual: false)
                    }
                }
            }
        }
    }

    /// Manually runs one watcher (or all enabled watchers) for an Agent right now.
    func checkNow(agentID: UUID, watcherID: UUID? = nil) {
        guard let agent = agentsLookup().first(where: { $0.id == agentID }) else { return }
        let targets = (agent.watchers ?? []).filter { w in
            if let watcherID { return w.id == watcherID }
            return w.enabled
        }
        for watcher in targets where !checkingWatchers.contains(watcher.id) {
            Task { @MainActor in
                await self.runWatcher(agent: agent, watcher: watcher, manual: true)
            }
        }
    }

    func runWatcher(agent: Companion.DeskAgent, watcher: Companion.DeskAgentWatcher, manual: Bool) async {
        guard checkingWatchers.insert(watcher.id).inserted else { return }
        defer { checkingWatchers.remove(watcher.id) }

        let now = Date()
        var points = AgentWatcherCheckpoints.load(checkpointsFile)
        let key = watcher.id.uuidString
        var state = points.watchers[key] ?? AgentWatcherCheckpoints.WatcherState()

        // Don't interrupt an agent session that's currently mid-reply on an automatic tick.
        if let session = sessionLookup?(agent.sessionID), session.isRunning, !manual {
            return
        }

        do {
            let discovered: [AgentWatchedItem]
            switch watcher.kind {
            case "agentBrowserEmail":
                let (scrape, tabID) = try await AgentBrowserEmailScraper.poll(url: watcher.url, preferredTabID: state.tabID)
                state.tabID = tabID
                if scrape.signedOut {
                    state.lastCheckedAt = now
                    state.lastProblem = "Sign in to \(AgentBrowserEmailScraper.resolveURL(watcher.url)) in Agent Browser so \(agent.name) can watch for new mail."
                    points.watchers[key] = state
                    points.save(checkpointsFile)
                    onStatusChange()
                    return
                }
                discovered = scrape.messages
            case "appleMail":
                let domain = watcher.account.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveDomain = domain.isEmpty ? "usarchery.org" : domain
                let account = try MailWatcher.accountID(domain: effectiveDomain, in: MailWatcher.shared.accountsFile)
                let after = state.mailAfterRow
                let indexFile = MailWatcher.shared.indexFile
                let rows = try await Task.detached {
                    try MailWatcher.messages(in: indexFile, account: account, after: after ?? 0, latestOnly: after == nil)
                }.value
                state.mailAfterRow = max(after ?? 0, rows.map(\.row).max() ?? 0)
                if after == nil {
                    state.seeded = true
                    state.lastCheckedAt = now
                    state.lastProblem = nil
                    points.watchers[key] = state
                    points.save(checkpointsFile)
                    onStatusChange()
                    return
                }
                discovered = rows.map {
                    AgentWatchedItem(
                        id: "mail:\($0.messageID)",
                        source: "email",
                        sender: $0.from,
                        senderEmail: $0.from,
                        subject: $0.subject,
                        preview: $0.summary,
                        timestamp: $0.received.formatted(date: .abbreviated, time: .shortened),
                        unread: true
                    )
                }
            default:
                return
            }

            state.lastCheckedAt = now
            state.lastProblem = nil

            // First-ever scan: seed seen IDs quietly so turning on a watcher never floods the chat.
            if !state.seeded {
                state.seeded = true
                points.watchers[key] = state
                points.recordSeen(discovered.map(\.id), for: watcher.id)
                points.save(checkpointsFile)
                RuntimeHooks.note("Watcher \u{201C}\(watcher.name)\u{201D} for \(agent.name) seeded \(discovered.count) existing items.")
                onStatusChange()
                return
            }

            let seenSet = Set(state.seenIDs)
            let unseen = discovered.filter { !seenSet.contains($0.id) }
            points.watchers[key] = state
            points.recordSeen(unseen.map(\.id), for: watcher.id)

            let kept = unseen.filter { AgentWatcherFilter.shouldKeep($0, watcher: watcher) }
            guard !kept.isEmpty else {
                points.save(checkpointsFile)
                onStatusChange()
                return
            }

            guard let session = sessionLookup?(agent.sessionID) else {
                points.watchers[key]?.lastProblem = "\(agent.name)'s chat session wasn't found."
                points.save(checkpointsFile)
                onStatusChange()
                return
            }

            session.ensureHistory()
            let startIndex = session.record.items.count
            let fullPrompt = AgentWatcherFilter.buildAskPrompt(agent: agent, watcher: watcher, items: kept)
            let noticeLine = AgentWatcherFilter.compactNoticeText(watcher: watcher, items: kept)

            activeTurns[session.id] = ActiveTurn(
                agentID: agent.id,
                agentName: agent.name,
                watcherID: watcher.id,
                watcherName: watcher.name,
                startIndex: startIndex,
                smartFilter: watcher.smartFilter
            )
            session.automaticTurn = true
            session.send(fullPrompt)
            // Replace the long prompt row with a sleek one-line watcher divider so the chat stays tidy.
            if startIndex < session.record.items.count, session.record.items[startIndex].kind == .user {
                session.record.items[startIndex] = DisplayItem(
                    id: session.record.items[startIndex].id,
                    kind: .notice,
                    text: noticeLine
                )
                session.onChange?(session)
            }

            points.save(checkpointsFile)
            RuntimeHooks.note("Watcher \u{201C}\(watcher.name)\u{201D} woke \(agent.name) for \(kept.count) new item(s).")
            onStatusChange()
        } catch {
            state.lastCheckedAt = now
            state.lastProblem = error.localizedDescription
            points.watchers[key] = state
            points.save(checkpointsFile)
            RuntimeHooks.note("Watcher \u{201C}\(watcher.name)\u{201D} for \(agent.name) failed: \(error.localizedDescription)")
            onStatusChange()
        }
    }

    /// Called from `RuntimeHooks.turnEnded` (right before `onChange` publishes `turn.finished`).
    /// If smart filtering returned `[NO_ACTION]`, suppresses the push notification and trims the
    /// silent watcher turn from the visible transcript so the Agent's chat stays clean.
    func handleTurnEnded(_ session: ChatSession) {
        guard let turn = activeTurns.removeValue(forKey: session.id) else { return }
        let suffix = turn.startIndex < session.record.items.count
            ? Array(session.record.items[turn.startIndex...])
            : []
        let finalReply = suffix.last(where: { $0.kind == .assistant && $0.phase == .final })?.text ?? ""

        if turn.smartFilter && AgentWatcherFilter.isNoActionReply(finalReply) {
            session.skipFinishedAlert = true
            if turn.startIndex <= session.record.items.count {
                session.record.items.removeSubrange(turn.startIndex..<session.record.items.count)
            }
            RuntimeHooks.note("Watcher \u{201C}\(turn.watcherName)\u{201D} smart-filtered noise for \(turn.agentName) (silent).")
            return
        }

        var points = AgentWatcherCheckpoints.load(checkpointsFile)
        var state = points.watchers[turn.watcherID.uuidString] ?? AgentWatcherCheckpoints.WatcherState()
        state.lastTriggeredAt = Date()
        points.watchers[turn.watcherID.uuidString] = state
        points.save(checkpointsFile)
        onStatusChange()
    }
}
