import SwiftUI

/// The list, day by day: Settings → What's New.
struct ChangelogList: View {
    var days: [Changelog.Day] = Changelog.days
    /// Shelby's devices and their versions, on top (Settings, not the note after an update).
    var devices: [DeviceVersion] = []
    var body: some View {
        List {
            if !devices.isEmpty { VersionsSection(devices: devices) }
            ForEach(days) { day in
                Section(day.title) {
                    ForEach(day.changes, id: \.self) { change in
                        Text(LocalizedStringKey(change)).font(.callout).padding(.vertical, 2)
                    }
                }
            }
        }
        .accessibilityIdentifier("changelog")
    }
}

/// Shown once after an update brings new lines: what changed since the last one seen, with
/// the way to the full list. Closing it marks them seen.
struct WhatsNewNote: View {
    let days: [Changelog.Day]
    var seeAll: (() -> Void)? = nil
    let close: () -> Void
    @State private var showingAll = false

    private var displayedDays: [Changelog.Day] {
        showingAll ? Changelog.days : days
    }

    private var hasMore: Bool {
        !showingAll && displayedDays != Changelog.days
    }

    var body: some View {
        NavigationStack {
            ChangelogList(days: displayedDays)
                .navigationTitle("What's New")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) }
                    if let seeAll {
                        ToolbarItem(placement: .cancellationAction) { Button("See All", action: seeAll) }
                    } else if hasMore {
                        ToolbarItem(placement: .cancellationAction) { Button("See All") { showingAll = true } }
                    }
                }
        }
        #if os(macOS)
        .frame(width: 520, height: 460)
        .quitsWithNote()
        #endif
    }
}

#if os(macOS)
private extension View {
    /// Lets the app quit with the note still up. macOS refuses to quit under a sheet, so a note
    /// nobody had closed kept an update from reopening the app. Quitting doesn't mark it seen: it's
    /// back, with the update's own lines, when the app reopens.
    @ViewBuilder func quitsWithNote() -> some View {
        if #available(macOS 15.4, *) { presentationPreventsAppTermination(false) } else { self }
    }
}
#endif

extension View {
    /// The What's New note, once per update with new lines (the newest day on the first launch
    /// that has the list).
    func whatsNewNote(seeAll: (() -> Void)? = nil) -> some View { modifier(WhatsNewOnUpdate(seeAll: seeAll)) }
}

private struct WhatsNewOnUpdate: ViewModifier {
    var seeAll: (() -> Void)?
    @AppStorage(Changelog.seenKey, store: AppPreferences.defaults) private var seen = ""
    @State private var showing: [Changelog.Day]?
    @State private var checkedThisLaunch = false

    func body(content: Content) -> some View {
        content
            .background {
                // Dedicated presentation host so sibling .sheet / .fullScreenCover modifiers
                // on the root view (Mac ContentView, iOS ChatterboxTabs) never collide with it.
                Color.clear
                    .sheet(isPresented: Binding(get: { showing != nil }, set: { if !$0 { done() } })) {
                        WhatsNewNote(days: showing ?? [], seeAll: seeAll.map { action in { done(); action() } }, close: done)
                    }
            }
            .task {
                guard !checkedThisLaunch else { return }
                // Not in tests: a sheet over the app would hide what they tap. That's the phone's
                // UI tests, and the Mac's test harnesses, which run the app's views in a plain
                // executable (no .app bundle, with fresh preferences that never saw the note).
                if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_HOST"] != nil
                    || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                    || Bundle.main.bundleURL.pathExtension != "app" { return }
                // Wait briefly so the window / TabView finishes mounting before presenting.
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                checkedThisLaunch = true
                let new = Changelog.since(seen)
                if !new.isEmpty { showing = new }
            }
    }

    private func done() { seen = Changelog.latest; showing = nil }
}
