import SwiftUI

// The open iPhone Duo's side rail. Closed, iOS runs a page's bar buttons down the rail by
// itself; open, it doesn't (the list's buttons sit over the list, and a session's were folded
// into a pill), so the top of the rail stood empty under the clock. Shelby (2026-11-20) wanted
// buttons there: this column, drawn in the rail's strip (the window's trailing safe area).
// A session shows Back, its ⋯ menu and Feedback; no session open, the page's
// ⋯ menu and Feedback.

@MainActor @Observable
final class MobileRail {
    static let shared = MobileRail()

    struct Session {
        let chat: UUID
        let back: () -> Void
        let settings: () -> Void
        /// Opens or closes the session's sidebar (About).
        let about: () -> Void
        /// Opens Agent Browser on the Mac that owns this session.
        let openBrowser: () -> Void
        let backend: String
        /// Its ⋯ items (the menu itself is the rail's, with the page's items after them).
        let menu: AnyView
    }

    /// The column is on screen: the list's own ⋯ steps aside (one ⋯, not two).
    var isDrawn = false
    /// The open session in each tab (by tab tag), while it shows in the open layout.
    private(set) var sessions: [String: Session] = [:]
    /// Each tab's own ⋯ items.
    private(set) var pageMenus: [String: AnyView] = [:]

    /// Drop menus and navigation closures belonging to the previous workspace.
    func clearWorkspace() {
        sessions.removeAll()
        pageMenus.removeAll()
    }

    func show(_ session: Session, in tab: String) { sessions[tab] = session }
    /// Only the session that registered takes itself away (another may have replaced it).
    func hide(_ chat: UUID, in tab: String) { if sessions[tab]?.chat == chat { sessions[tab] = nil } }
    func setPageMenu(_ menu: AnyView, in tab: String) { pageMenus[tab] = menu }
}

/// The open Duo's search field, placed by each list page at the top of what scrolls, so it
/// scrolls away with the sessions (Shelby, 2026-11-20). Nil elsewhere (iOS's search there).
private struct ListSearchFieldKey: EnvironmentKey { static let defaultValue: AnyView? = nil }
extension EnvironmentValues {
    var listSearchField: AnyView? {
        get { self[ListSearchFieldKey.self] }
        set { self[ListSearchFieldKey.self] = newValue }
    }
}

/// Which tab a view is in, so its rail buttons go to that tab.
private struct RailTabKey: EnvironmentKey { static let defaultValue = "" }
extension EnvironmentValues {
    var railTab: String {
        get { self[RailTabKey.self] }
        set { self[RailTabKey.self] = newValue }
    }
}

/// The column, in the trailing strip, below the clock and above the tab icons. Only when the
/// window is wide (the open Duo) and has a strip on its trailing side.
struct MobileRailColumn: View {
    let tab: String
    /// The tab icons' group, measured from Shelby's screenshot: 48 points wide, centered 6
    /// points left of the strip's middle.
    static let width: CGFloat = 48
    static let nudge: CGFloat = 6
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(MobileStore.self) private var store
    private var rail: MobileRail { .shared }

    var body: some View {
        GeometryReader { geometry in
            let strip = geometry.safeAreaInsets.trailing
            if sizeClass == .regular, strip >= 40 {
                let fullHeight = geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom
                // Below the clock and battery, as in Shelby's screenshots (~16% down the screen).
                let top = fullHeight * 0.16 - geometry.safeAreaInsets.top
                column
                    .onAppear { rail.isDrawn = true }
                    .onDisappear { rail.isDrawn = false }
                    .frame(width: strip)
                    .fixedSize(horizontal: false, vertical: true)
                    .offset(x: geometry.size.width, y: top)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("open-rail")
            }
        }
    }

    @ViewBuilder private var column: some View {
        let session = rail.sessions[tab]
        let page = rail.pageMenus[tab]
        // Agent Browser in the session's place: Back and the globe put it away.
        let browser = store.hosts?.browserBesidePresentation != nil ? store.hosts : nil
        if session != nil || page != nil {
            VStack(spacing: 6) {
                if let session {
                    railButton("chevron.left", label: "Back", id: "rail-back", action: browser.map { hosts in { hosts.dismissAgentBrowser() } } ?? session.back)
                    railButton("sidebar.right", label: "Session Sidebar", id: "header-sidebar", action: session.about)
                }
                // One ⋯: the session's items, then the page's (Settings, Archived, layout…).
                Menu {
                    if let session { session.menu; if page != nil { Divider() } }
                    if let page { page }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3.weight(.semibold))
                        .frame(width: 44, height: 48)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(session == nil ? "Menu" : "Session Menu")
                .accessibilityIdentifier("rail-menu")
                railButton("globe", label: "Agent Browser", id: "rail-browser") {
                    if let browser {
                        browser.dismissAgentBrowser()
                    } else if let session {
                        session.openBrowser()
                    } else if tab == ChatListView.Page.agents.rawValue {
                        (store.hosts?.primaryStudioHost ?? store).openAgentBrowser()
                    } else {
                        store.openAgentBrowser()
                    }
                }
                .foregroundStyle(browser == nil ? Color.primary : Color.accentColor)
            }
            .foregroundStyle(.primary)
            .padding(.vertical, 8)
            .frame(width: Self.width)
            .modifier(RailGlass())
            // On the tab icons' center line, which sits a little left of the strip's middle
            // (Shelby's screenshot, 2026-11-20).
            .frame(maxWidth: .infinity)
            .offset(x: -Self.nudge)
        }
    }

    private func railButton(_ symbol: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .frame(width: 44, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

/// The same glass as iOS's own tab group below it; a plain dark capsule before iOS 26.
private struct RailGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular, in: Capsule(style: .continuous))
        } else {
            content.background(Capsule(style: .continuous).fill(Color(uiColor: .secondarySystemBackground)))
        }
    }
}
