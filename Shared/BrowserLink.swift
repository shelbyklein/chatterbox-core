import Foundation

/// A link (or a button under a reply) that opens Agent Browser: `chatterbox://browser` on its own,
/// with `tab=<id>` for one tab, with `url=<address>` for a page, or with both: the tab while it's
/// open, its page once it isn't (after the browser restarted, say). One set of rules for the Mac and
/// the phone: what the link says, and what to do next with the tabs there are.
struct BrowserLink: Hashable, Sendable {
    var tab: String?
    var url: String?

    /// Only opens the browser, at the chat's usual tab.
    var isPlain: Bool { tab == nil && url == nil }

    init(tab: String? = nil, url: String? = nil) {
        self.tab = tab
        self.url = url.flatMap(Self.address)
    }

    /// Nil when this isn't an Agent Browser link. An address it won't open (`javascript:` and the
    /// like) is left out, so such a link still opens the browser.
    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased() == "open:browser" { self.init(); return }
        guard let start = ["chatterbox://browser", "\(Flavor.current.urlScheme)://browser"]
            .first(where: { text.lowercased().hasPrefix($0) }) else { return nil }
        var rest = text.dropFirst(start.count)
        if rest.hasPrefix("/") { rest = rest.dropFirst() }
        guard rest.isEmpty || rest.hasPrefix("?") || rest.hasPrefix("#") else { return nil }
        guard rest.hasPrefix("?") else { self.init(); return }
        var query = String(rest.dropFirst())
        var whole: String?
        // An address written in as it is (`url=https://site/?a=1&b=2`) runs to the end of the link.
        if let found = query.range(of: #"(^|&)url=(https?|file)://"#, options: [.regularExpression, .caseInsensitive]),
           let equals = query[found].firstIndex(of: "=") {
            var value = String(query[query.index(after: equals)...])
            query = String(query[..<found.lowerBound])
            if let tail = value.range(of: #"&tab=[0-9A-Fa-f]{32}$"#, options: .regularExpression) {
                query += value[tail]
                value = String(value[..<tail.lowerBound])
            }
            whole = value
        } else if let hash = query.firstIndex(of: "#") {
            query = String(query[..<hash])
        }
        func value(_ name: String) -> String? {
            for part in query.split(separator: "&") {
                let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, pair[0].lowercased() == name else { continue }
                let text = (pair[1].removingPercentEncoding ?? String(pair[1])).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
            return nil
        }
        self.init(tab: value("tab"), url: whole ?? value("url"))
    }

    /// The address to open for what was written: web pages and files on the Mac only.
    static func address(_ written: String) -> String? {
        let text = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.range(of: #"^(https?|file)://."#, options: [.regularExpression, .caseInsensitive]) != nil { return text }
        if text.contains("://") { return nil }
        if text.hasPrefix("/") { return URL(fileURLWithPath: text).absoluteString }
        // "localhost:3000" and "site.com:8080/page" are places; "javascript:…" and "data:…" aren't.
        if text.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*:(?!\d)"#, options: .regularExpression) != nil { return nil }
        if text.lowercased().hasPrefix("localhost") { return "http://\(text)" }
        if !text.contains(" "), text.contains(".") { return "https://\(text)" }
        let words = text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
        return "https://www.google.com/search?q=\(words)"
    }

    /// The same page: the whole address counts, its query and the part after "#" too.
    static func same(_ a: String, _ b: String) -> Bool { canonical(a) == canonical(b) }

    private static func canonical(_ address: String) -> String {
        guard let url = URL(string: address), var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return address }
        parts.scheme = parts.scheme?.lowercased()
        parts.percentEncodedHost = parts.percentEncodedHost?.lowercased()
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        return parts.string ?? address
    }

    // MARK: - What to do next

    struct Page: Equatable, Sendable {
        var id: String
        var url: String
    }

    enum Step: Equatable, Sendable {
        /// Show this tab as it is. `byAddress`: it was found by its page, not named by the link.
        case select(String, byAddress: Bool)
        /// The chat's tabs are only saved (the browser restarted): reopen them first. `showing` is
        /// the saved tab the link asks for; without one, ask again once they're open.
        case restore(group: String, showing: Int?)
        /// Open the page in a tab of its own. `reusing` is an empty tab nobody uses.
        case open(String, into: Home, reusing: String?)
        /// The chat's usual tab. `closed`: the link's own tab is gone, and there's no page to open.
        case usual(closed: Bool)
    }

    enum Home: Equatable, Sendable {
        case group(String)
        /// The chat has no group yet.
        case newGroup(chat: String)
        /// Opened outside a chat, or the chat's saved tabs couldn't be reopened: a tab added to
        /// that group would replace them.
        case ungrouped
    }

    /// `canRestore` is false once reopening the chat's tabs was tried.
    func step(tabs: [Page], groups: [Companion.BrowserTabGroup], chat: String?, canRestore: Bool = true) -> Step {
        if isPlain { return .usual(closed: false) }
        if let tab, let live = tabs.first(where: { $0.id.caseInsensitiveCompare(tab) == .orderedSame }) {
            return .select(live.id, byAddress: false)
        }
        let own = chat.flatMap { chat in groups.first { $0.sessionID?.caseInsensitiveCompare(chat) == .orderedSame } }
        if let url {
            let open = tabs.filter { Self.same($0.url, url) }
            // Another chat's tab is only ever shown when the link names it.
            let others = Set(groups.filter { $0.sessionID?.isEmpty == false && $0.id != own?.id }.flatMap(\.tabIDs))
            let match = open.first { $0.id == own?.activeTabID && own?.tabIDs.contains($0.id) == true }
                ?? open.first { own?.tabIDs.contains($0.id) == true }
                ?? open.first { !others.contains($0.id) }
            if let match { return .select(match.id, byAddress: true) }
        }
        if let own, own.isRestorable, canRestore {
            return .restore(group: own.id, showing: url.flatMap { url in own.savedTabs.firstIndex { Self.same($0.url, url) } })
        }
        guard let url else { return .usual(closed: true) }
        let claimed = Set(groups.flatMap(\.tabIDs))
        let empty = tabs.first { !claimed.contains($0.id) && ($0.url.isEmpty || $0.url == "about:blank" || $0.url.hasPrefix("chrome://newtab")) }
        let home: Home = own.map { $0.isRestorable ? .ungrouped : .group($0.id) } ?? chat.map { .newGroup(chat: $0) } ?? .ungrouped
        return .open(url, into: home, reusing: empty?.id)
    }

    /// A report on this Mac is shown again as it was left, unless its file changed after the page
    /// loaded (`loadedAt`, the page's performance.timeOrigin): then it needs a reload.
    static func fileChanged(_ address: String, since loadedAt: Double) -> Bool {
        guard let url = URL(string: address), url.isFileURL,
              let changed = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date else { return false }
        return changed.timeIntervalSince1970 * 1000 > loadedAt
    }
}
