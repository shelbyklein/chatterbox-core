import Foundation

/// Single writer in the Mac service. The two viewers and CLI report use without
/// having to edit each other's group files or touch a tab just to list it.
@MainActor
final class BrowserHousekeeping {
    static let shared = BrowserHousekeeping()
    typealias Row = BrowserLibrary.Row
    typealias Request = BrowserLibrary.Request
    typealias Page = DaemonBrowserBridge.RawTab
    typealias Group = Companion.BrowserTabGroup
    private let bridge = DaemonBrowserBridge.shared
    private var root: URL { bridge.browserRoot }
    private var groups: BrowserTabGroupStore { BrowserTabGroupStore(browserRoot: root) }
    private var file: URL { root.appendingPathComponent("tab-library.json") }
    private var busy = false
    private let day: Double = 86400

    struct Use: Codable {
        var time: Double
        var session: String?
    }
    struct Visit: Codable, Equatable {
        var url: String
        var time: Double
        var pinned = false
    }
    struct History: Codable, Equatable {
        var options = BrowserLibrary.Options()
        var visits: [String: Visit] = [:]
        var closed: [Row] = []
        var savedSince: [String: Double] = [:]
    }

    private func load() throws -> History {
        guard FileManager.default.fileExists(atPath: file.path) else { return History() }
        return try JSONDecoder().decode(History.self, from: Data(contentsOf: file))
    }

    private func save(_ history: History) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(history).write(to: file, options: .atomic)
    }

    private func use(_ path: String) -> Use? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { return nil }
        return try? JSONDecoder().decode(Use.self, from: data)
    }

    /// A tab visited between sweeps must still get a fresh idle clock. Each
    /// viewer has its own marker and never overwrites the agent's usage lease.
    func viewed(_ tab: String, onMac: Bool) {
        let time = Date().timeIntervalSince1970
        let stamp = Use(time: time, session: tab)
        let folder = root.appendingPathComponent("tab-use")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stamp) {
            try? data.write(to: folder.appendingPathComponent("view-" + tab), options: .atomic)
            if onMac { try? data.write(to: root.appendingPathComponent("mac-view.json"), options: .atomic) }
        }
    }

    func start(sessions: @escaping () -> [ChatSession]) {
        Task {
            while !Task.isCancelled {
                // No launch, navigation or group restoration during maintenance.
                _ = try? await perform(.init(action: .list), automatic: true, sessions: sessions)
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private func active(_ session: ChatSession?) -> Bool {
        guard let session else { return false }
        return session.isRunning || session.awaitingHostResume
    }

    private func protection(_ id: String, group: Group?, current: String?, sessionsByID: [UUID: ChatSession],
                            mac: Use?, recent: Use?, now: Double) -> String? {
        if id == current || id == bridge.viewedTabID { return "Viewing" }
        if let mac, mac.session == id, now - mac.time < 30 { return "Viewing on Mac" }
        if let recent, now - recent.time < 60 { return "In use" }
        let owners = [group?.sessionID, recent?.session].compactMap { $0.flatMap(UUID.init(uuidString:)) }
        if owners.contains(where: { active(sessionsByID[$0]) }) { return "Agent working" }
        return nil
    }

    /// Passive tab polling never renews the idle clock. A changed URL is new activity.
    func inventory(_ pages: [Page], stored: [Group], sessions: [ChatSession], current: String?,
                   history: inout History, now: Double) -> [Row] {
        let live = Set(pages.map(\.id))
        var rows: [Row] = []
        let mac = use("mac-view.json")
        let sessionsByID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for tab in pages {
            let group = stored.first { $0.tabIDs.contains(tab.id) }
            var visit = history.visits[tab.id] ?? Visit(url: tab.url, time: now)
            if visit.url != tab.url { visit.url = tab.url; visit.time = now }
            // Chrome recreates targets on restart. Reassociate a previous pin once.
            if history.visits[tab.id] == nil, let old = history.visits.first(where: {
                !live.contains($0.key) && $0.value.pinned && $0.value.url == tab.url
            }) {
                visit.pinned = true
                history.visits[old.key] = nil
            }
            let last = use("tab-use/" + tab.id)
            if let last { visit.time = max(visit.time, last.time) }
            if let viewed = use("tab-use/view-" + tab.id) { visit.time = max(visit.time, viewed.time) }
            if let mac, mac.session == tab.id { visit.time = max(visit.time, mac.time) }
            if tab.id == bridge.viewedTabID || tab.id == current { visit.time = now }
            history.visits[tab.id] = visit
            let owner = group?.sessionID.flatMap(UUID.init(uuidString:)).flatMap { sessionsByID[$0] }
            let label = Companion.BrowserTab(id: tab.id, title: tab.title, url: tab.url).displayTitle
            var row = Row(id: tab.id, title: label, url: tab.url, group: group?.name, groupID: group?.id,
                          pinned: visit.pinned, lastUsed: visit.time)
            row.protectedBy = protection(tab.id, group: group, current: current, sessionsByID: sessionsByID, mac: mac, recent: last, now: now)
            if group == nil { row.reasons.append("Unassigned") }
            if group?.sessionID != nil && owner == nil { row.reasons.append("Missing thread") }
            if owner?.record.archivedAt != nil { row.reasons.append("Archived thread") }
            if now - visit.time >= day { row.reasons.append("Idle for \(Int((now - visit.time)/day))d") }
            rows.append(row)
        }
        history.visits = history.visits.filter { live.contains($0.key) || $0.value.pinned }
        // Keep the protected, linked or most recently used copy. Match exact
        // addresses only, including query and fragment.
        let ordered = rows.indices.sorted {
            func priority(_ row: Row) -> Int {
                if row.pinned || row.protectedBy != nil { return 2 }
                return row.groupID == nil ? 0 : 1
            }
            let a = rows[$0], b = rows[$1]
            return priority(a) == priority(b) ? a.lastUsed > b.lastUsed : priority(a) > priority(b)
        }
        var seen: Set<String> = []
        for i in ordered where Self.reopenable(rows[i].url) {
            if !seen.insert(rows[i].url).inserted { rows[i].reasons.insert("Duplicate", at: 0) }
        }
        var savedSince: [String: Double] = [:]
        for group in stored where group.tabIDs.isEmpty {
            let since = max(history.savedSince[group.id] ?? now, group.updatedAt ?? 0)
            savedSince[group.id] = since
            let linked = group.sessionID.flatMap(UUID.init(uuidString:)).flatMap { sessionsByID[$0] }
            var row = Row(id: "group:" + group.id, title: group.name, url: "", groupID: group.id,
                          saved: group.savedTabs, lastUsed: since)
            if active(linked) { row.protectedBy = "Agent working" }
            if group.savedTabs.contains(where: { saved in history.visits.values.contains { $0.pinned && $0.url == saved.url } }) {
                row.protectedBy = "Pinned tab"
            }
            if group.savedTabs.isEmpty { row.reasons = ["Empty group"] }
            else if now - since >= Double(history.options.savedDays == 0 ? 30 : history.options.savedDays) * day {
                row.reasons = ["Unused saved group"]
            }
            rows.append(row)
        }
        history.savedSince = savedSince
        return rows.sorted { $0.pinned == $1.pinned ? $0.lastUsed > $1.lastUsed : $0.pinned }
    }

    func shouldClose(_ row: Row, options: BrowserLibrary.Options, now: Double) -> Bool {
        guard options.automatic, !row.pinned, row.protectedBy == nil else { return false }
        if row.saved != nil { return options.savedDays > 0 && now - row.lastUsed >= Double(options.savedDays) * day }
        return (options.closeArchived && row.reasons.contains("Archived thread")) ||
            (options.idleDays > 0 && now - row.lastUsed >= Double(options.idleDays) * day)
    }

    private static func reopenable(_ address: String) -> Bool {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "file"].contains(scheme) && url.user == nil && url.password == nil
    }

    /// Probe only a specific candidate, without switching the visible tab. Read
    /// a Boolean, never form contents. Unknown state (including frames we can't
    /// inspect) is a veto. A failed check keeps the tab open.
    private func safeToClose(_ tab: Page) async -> Bool {
        guard let raw = tab.webSocketDebuggerUrl, let url = URL(string: raw),
              ["127.0.0.1", "localhost"].contains(url.host), url.scheme == "ws" else { return false }
        let socket = URLSession.shared.webSocketTask(with: url)
        socket.resume()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { socket.cancel() }
        }
        defer { timeout.cancel(); socket.cancel() }
        let expression = #"""
        (() => {
          const clean = root => {
            for (const e of root.querySelectorAll('input,textarea,select,[contenteditable],iframe,frame')) {
              if (e.isContentEditable && e.textContent.trim()) return false;
              if (e.matches('iframe,frame') && (!e.contentDocument || !clean(e.contentDocument))) return false;
              if (e.matches('textarea,input:not([type=hidden])') &&
                  (e.value !== e.defaultValue || e.checked !== e.defaultChecked)) return false;
              if (e.options) {
                const options = Array.from(e.options);
                const implicit = !e.multiple && !options.some(o => o.defaultSelected);
                if (options.some((o,i) => o.selected !== (implicit ? i === 0 : o.defaultSelected))) return false;
              }
            }
            for (const e of root.querySelectorAll('*')) if (e.shadowRoot && !clean(e.shadowRoot)) return false;
            return true;
          };
          return location.href === EXPECTED_URL && !(VISIBLE_BROWSER && document.visibilityState === "visible") && clean(document);
        })()
        """#
        do {
            let address = String(decoding: try JSONEncoder().encode(tab.url), as: UTF8.self)
            let command: [String: Any] = ["id": 1, "method": "Runtime.evaluate", "params": [
                "expression": expression.replacingOccurrences(of: "VISIBLE_BROWSER", with: bridge.readBrowserMode(running: true) == "visible" ? "true" : "false")
                    .replacingOccurrences(of: "EXPECTED_URL", with: address),
                "returnByValue": true, "silent": true, "timeout": 1000
            ]]
            let data = try JSONSerialization.data(withJSONObject: command)
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
            guard case .string(let message) = try await socket.receive(),
                  let response = try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any],
                  let result = response["result"] as? [String: Any],
                  let value = result["result"] as? [String: Any] else { return false }
            return value["value"] as? Bool == true
        } catch { return false }
    }

    private func remember(_ row: Row, in history: inout History, now: Double) {
        guard history.options.recoveryDays > 0, Self.reopenable(row.url) else { return }
        var closed = row
        closed.id = UUID().uuidString
        closed.lastUsed = now
        closed.reasons = []
        closed.protectedBy = nil
        history.closed.insert(closed, at: 0)
    }

    func perform(_ request: Request, automatic: Bool = false,
                 sessions: () -> [ChatSession]) async throws -> BrowserLibrary {
        guard !busy else { throw RuntimeFailure("The browser is updating tabs. Try again in a moment.") }
        busy = true
        defer { busy = false }
        let original = try load()
        var history = original
        let now = Date().timeIntervalSince1970
        if request.action == .configure {
            guard let options = request.options, [0,1,3,7,14,30].contains(options.idleDays),
                  [0,7,14,30,60,90].contains(options.savedDays), [0,1,7,14,30].contains(options.recoveryDays)
            else { throw RuntimeFailure("Invalid cleanup settings.") }
            history.options = options
        }
        history.closed.removeAll { now - $0.lastUsed >= day * Double(history.options.recoveryDays) }
        if history != original { try save(history) }
        var result = BrowserLibrary(recentlyClosed: history.closed, options: history.options)
        guard let pages = await bridge.fetchRawTabs() else {
            guard request.action == .list || request.action == .configure else {
                throw RuntimeFailure("Start Agent Browser before managing tabs.")
            }
            result.message = "Start Agent Browser to manage open tabs."
            return result
        }
        let live = pages.map { BrowserTabGroupStore.LiveTab(id: $0.id, title: $0.title, url: $0.url) }
        let stored = groups.reconcile(liveTabs: live)
        let rows = inventory(pages, stored: stored, sessions: sessions(), current: request.current,
                             history: &history, now: now)
        result.rows = rows
        if history != original { try save(history) }
        let id = request.id ?? ""
        var targets: [Row] = []
        if automatic {
            guard history.options.automatic, bridge.readBrowserMode(running: true) == "headless" else { return result }
            targets = Array(rows.filter { shouldClose($0, options: history.options, now: now) }.prefix(10))
        } else {
            switch request.action {
            case .list, .configure: return result
            case .pin, .unpin:
                guard let index = rows.firstIndex(where: { $0.id == id && $0.saved == nil }) else {
                    throw RuntimeFailure("That tab is no longer open.")
                }
                let pin = request.action == .pin
                history.visits[id]?.pinned = pin
                history.visits[id]?.time = now
                result.rows[index].pinned = pin
                try save(history)
                return result
            case .recover:
                guard let entry = history.closed.first(where: { $0.id == id }),
                      Self.reopenable(entry.url), let opened = await bridge.createChromeTab(url: entry.url) else {
                    throw RuntimeFailure("Couldn't reopen the page. Refresh the list and try again.")
                }
                let tab = BrowserTabGroupStore.LiveTab(id: opened, title: entry.title, url: entry.url)
                if let gid = entry.groupID, stored.contains(where: { $0.id == gid }) {
                    _ = groups.assignTab(tab, toGroup: gid)
                }
                history.visits[opened] = Visit(url: entry.url, time: now, pinned: entry.pinned)
                history.closed.removeAll { $0.id == id }
                try save(history)
                result.opened = opened
                result.recentlyClosed = history.closed
                return result
            case .cleanup:
                let reviewed = request.targets ?? []
                targets = rows.filter { row in
                    row.isCandidate && reviewed.contains {
                        $0.id == row.id && $0.url == row.url && $0.groupID == row.groupID &&
                        $0.saved == row.saved && $0.lastUsed == row.lastUsed && $0.reasons == row.reasons
                    }
                }
            case .close:
                targets = rows.filter { $0.id == id && $0.saved == nil }
            case .closeGroup:
                targets = rows.filter { $0.groupID == id }
            }
        }

        var closed = Set<String>()
        var kept = Set<String>()
        for row in targets {
            let single = request.action == .close
            if let saved = row.saved, let gid = row.groupID {
                guard !row.pinned, row.protectedBy == nil,
                      let group = groups.loadGroups().first(where: { $0.id == gid }),
                      group == stored.first(where: { $0.id == gid }), group.tabIDs.isEmpty,
                      !sessions().contains(where: { $0.id.uuidString.lowercased() == group.sessionID?.lowercased() && active($0) })
                else { continue }
                for tab in saved {
                    var snapshot = row
                    snapshot.saved = nil
                    snapshot.title = tab.displayTitle
                    snapshot.url = tab.url
                    remember(snapshot, in: &history, now: now)
                }
                try save(history)
                _ = groups.ungroup(gid)
                history.savedSince[gid] = nil
                closed.insert(row.id)
                continue
            }
            guard let page = pages.first(where: { $0.id == row.id }) else { continue }
            if !single {
                guard !row.pinned, row.protectedBy == nil else { continue }
                guard await safeToClose(page) else { kept.insert(row.id); continue }
                let group = groups.loadGroups().first { $0.tabIDs.contains(row.id) }
                let liveSessions = Dictionary(sessions().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                guard group?.id == row.groupID,
                      protection(row.id, group: group, current: request.current, sessionsByID: liveSessions,
                                 mac: use("mac-view.json"), recent: use("tab-use/" + row.id),
                                 now: Date().timeIntervalSince1970) == nil else { continue }
            }
            guard let url = URL(string: "\(bridge.baseHTTPURL)/json/close/\(row.id)") else { continue }
            // Write recovery data before closing. Never drop group metadata on a failed close.
            var next = history
            remember(row, in: &next, now: now)
            try save(next)
            let response = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 2))
            try? await Task.sleep(for: .milliseconds(100))
            guard (response?.1 as? HTTPURLResponse)?.statusCode == 200,
                  let remaining = await bridge.fetchRawTabs(), !remaining.contains(where: { $0.id == row.id }) else {
                try save(history)
                kept.insert(row.id)
                continue
            }
            history = next
            history.visits[row.id] = nil
            for name in [row.id, "view-" + row.id] {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("tab-use/" + name))
            }
            _ = groups.recordTabClosed(row.id, url: row.url)
            closed.insert(row.id)
        }
        if request.action == .closeGroup, !targets.isEmpty, closed.count == targets.count,
           let group = groups.loadGroups().first(where: { $0.id == id }), group.tabIDs.isEmpty, group.savedTabs.isEmpty {
            _ = groups.ungroup(id)
        }
        if !closed.isEmpty { try save(history) }
        if request.action == .close && closed.isEmpty { throw RuntimeFailure("Couldn't close this tab.") }
        result.rows.removeAll { closed.contains($0.id) }
        for i in result.rows.indices where kept.contains(result.rows[i].id) {
            result.rows[i].protectedBy = "Unsaved input or unable to verify"
        }
        result.recentlyClosed = history.closed
        let skipped = (request.targets?.count ?? targets.count) - closed.count
        result.message = "\(closed.count) removed" + (skipped > 0 ? " · \(skipped) kept for safety" : "")
        return result
    }
}
