import AppKit
import SwiftUI

/// "Main thread", beside a chat's name.
struct MainThreadLabel: View {
    let space: String
    var body: some View {
        Text("Main thread")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.vertical, 2.5)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
            .lineLimit(1).fixedSize()
            .help("Opening \(space) goes to this thread")
            .accessibilityIdentifier("main-thread-label")
    }
}

/// A Start Fresh that's running, or why it stopped and what to do.
struct FreshStartNotice: View {
    let session: ChatSession
    @Environment(AppModel.self) private var model

    var body: some View {
        if let fresh = session.record.freshStart {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let why = fresh.failed {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("Nothing was changed. " + why).fixedSize(horizontal: false, vertical: true)
                    } else {
                        ProgressView().controlSize(.mini)
                        Text("Starting fresh: bringing STATUS.md up to date first.").fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                if fresh.failed != nil {
                    FlowLayout(spacing: 6) {
                        Button("Try Again") { model.startFresh(session) }
                        Button("Start Anyway with the Current STATUS.md") { model.startFresh(session, anyway: true) }
                        Button("Not Now") { model.cancelFresh(session) }
                    }
                    .controlSize(.small)
                }
            }
            .font(.callout)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.12))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("fresh-start-notice")
        }
    }
}

/// The questions and problems about main threads, over the whole window.
struct SpaceMainDialogs: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content
            .alert("Start \u{201C}\(model.startingFresh?.title ?? "")\u{201D} fresh?", isPresented: shown(\.startingFresh), presenting: model.startingFresh) { session in
                Button("Start Fresh") { model.startFresh(session) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It first brings STATUS.md up to date, which takes one reply. Then a new main thread picks up from the Space\u{2019}s files, and this one moves to Archived with its history.")
            }
            .alert("Archive \(model.archivingMain.flatMap { model.mainSpace(of: $0)?.name } ?? "this Space")\u{2019}s main thread?",
                   isPresented: shown(\.archivingMain), presenting: model.archivingMain) { session in
                Button("Start Fresh Instead") { model.startFresh(session) }
                Button("Archive", role: .destructive) { model.archive(session) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Archiving leaves the Space without a main thread. Start Fresh archives this one too, but first saves where things stand and puts a new main thread in its place.")
            }
            .alert("Main thread", isPresented: Binding(get: { model.spaceProblem != nil }, set: { if !$0 { model.spaceProblem = nil } })) {
                Button("OK") { model.spaceProblem = nil }
            } message: { Text(model.spaceProblem ?? "") }
            .onChange(of: StudioClient.shared.directory, initial: true) { _, rows in model.dropStaleMains(peers: rows) }
    }

    private func shown(_ path: ReferenceWritableKeyPath<AppModel, ChatSession?>) -> Binding<Bool> {
        Binding(get: { model[keyPath: path] != nil }, set: { if !$0 { model[keyPath: path] = nil } })
    }
}

/// The thread menu's main thread choices, for a thread in a Space.
struct MainThreadMenu: View {
    let session: ChatSession
    let model: AppModel

    var body: some View {
        if session.record.archivedAt == nil, model.canBeMain(session) {
            if session.record.mainSince != nil {
                Button("Start Fresh\u{2026}", systemImage: "arrow.counterclockwise") { model.startingFresh = session }
                    .disabled(session.isRunning || (session.record.freshStart != nil && session.record.freshStart?.failed == nil))
                Button("Stop Being Main Thread", systemImage: "star.slash") { model.setMain(session, false) }
            } else {
                Button("Make Main Thread", systemImage: "star") { model.setMain(session, true) }
            }
        }
    }
}
