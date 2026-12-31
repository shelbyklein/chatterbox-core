import PDFKit
import QuickLook
import WebKit
import SwiftUI
import UniformTypeIdentifiers

struct MobilePDFButton: View {
    let file: Companion.File
    let chat: UUID
    @State private var reviewing = false
    var body: some View {
        Button { reviewing = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "doc.richtext").font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name).lineLimit(2)
                    Text(file.byteCount.map { "PDF · " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "PDF · Tap to review")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption)
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Review PDF: " + file.name)
        .fullScreenCover(isPresented: $reviewing) { MobilePDFViewer(file: file, chat: chat) }
    }
}

struct MobilePDFViewer: View {
    let file: Companion.File
    let chat: UUID
    /// After Comment puts feedback in the session's message box (Saved PDFs opens the session).
    var commented: () -> Void = {}
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var entry: MobilePDFCache.Entry?
    @State private var downloading = false
    @State private var received: Int64 = 0
    @State private var expected: Int64 = 0
    @State private var problem: String?
    @State private var task: Task<Void, Never>?
    @State private var exporting = false
    @State private var sharing = false
    @State private var page = 0
    @State private var pageCount = 0
    /// The open document, once loaded (and unlocked), for Comment.
    @State private var document: PDFDocument?
    @State private var commenting: MobileReviewRequest?
    /// Pages two at a time, as a printed spread (cover alone, then 2–3, 4–5…); remembered.
    @AppStorage("mobilePDFSpreads") private var spreads = false
    private var pageLabel: String { pageCount > 0 ? "\(page + 1) of \(pageCount)" : "" }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if downloading {
                    VStack(spacing: 8) {
                        if expected > 0 { ProgressView(value: Double(received), total: Double(expected)) }
                        else { ProgressView() }
                        HStack {
                            Text("Downloading \(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))").font(.caption)
                            Spacer()
                            Button("Cancel Download") { task?.cancel() }
                        }
                    }.padding()
                }
                if let problem {
                    VStack(spacing: 8) {
                        Text(problem).font(.callout)
                        Button("Try Again") { load(force: true) }.disabled(downloading)
                    }.padding()
                }
                if let entry {
                    PDFReviewDocument(url: entry.url, revision: entry.savedAt, spreads: spreads,
                                      pageChanged: { page = $0; pageCount = $1 }, ready: { document = $0 })
                        .accessibilityIdentifier("pdfReviewSurface")
                } else if !downloading && problem == nil {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { Spacer() }
            }
            .navigationTitle(file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { task?.cancel(); dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { spreads.toggle() } label: {
                        Image(systemName: "book.pages").foregroundStyle(spreads ? Color.accentColor : Color.primary)
                    }
                    .accessibilityLabel(spreads ? "Show Single Pages" : "Show as Spreads")
                    .accessibilityIdentifier("pdf-spreads")
                    .disabled(entry == nil || pageCount < 2)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { load(force: true) } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Refresh PDF").disabled(downloading)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { exporting = true } label: { Label("Save to Files", systemImage: "folder.badge.plus") }.disabled(entry == nil)
                    Spacer()
                    Text(pageLabel).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { sharing = true } label: { Label("Share", systemImage: "square.and.arrow.up") }.disabled(entry == nil)
                    // Tap a spot or drag a box on the page showing, with a note for each.
                    Button {
                        if let document { commenting = MobileReviewRequest(source: .pdf(document, name: file.name, page: page)) }
                    } label: { Label("Comment", systemImage: "text.bubble") }
                        .labelStyle(.titleAndIcon)
                        .disabled(document == nil)
                }
            }
            .sheet(isPresented: $exporting) { if let entry { FileExportPicker(url: entry.url) } }
            .sheet(isPresented: $sharing) { if let entry { FileShareSheet(url: entry.url) } }
            .fullScreenCover(item: $commenting) { request in
                MobileReviewView(source: request.source, initialTool: .comment) { result in
                    // Into this session's message box, then back to the session to send it.
                    store.composer(for: chat).add(result)
                    commenting = nil
                    task?.cancel()
                    dismiss()
                    commented()
                }
            }
            .task { load() }
            .onDisappear { task?.cancel() }
        }
    }

    private func load(force: Bool = false) {
        guard !downloading else { return }
        task = Task {
            let hostID = store.hostID
            let cached = await Task.detached { MobilePDFCache.cached(file, chat: chat, hostID: hostID) }.value
            if entry == nil { entry = cached }
            if !force, let cached, cached.file.revision == file.revision { return }
            downloading = true; received = 0; expected = file.byteCount ?? 0; problem = nil
            defer { downloading = false }
            do {
                let saved = try await store.downloadPDF(file, in: chat) { bytes, total in
                    received = bytes; if total > 0 { expected = total }
                }
                try Task.checkCancellation()
                entry = saved
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    problem = entry == nil ? "Download cancelled. Tap Try Again to download the PDF." : "Download cancelled. Showing the saved copy."
                } else {
                    problem = entry == nil ? error.localizedDescription : "Showing the saved copy. " + error.localizedDescription
                }
            }
        }
    }
}

private struct PDFReviewDocument: View {
    let url: URL
    let revision: Date
    var spreads = false
    /// The page showing (0-based) and the page count.
    let pageChanged: (Int, Int) -> Void
    /// The document once it's readable: loaded, and unlocked if it has a password.
    let ready: (PDFDocument?) -> Void
    @State private var document: PDFDocument?
    @State private var password = ""
    @State private var locked = false
    @State private var incorrect = false
    var body: some View {
        Group {
            if locked {
                VStack(spacing: 16) {
                    Label("Password-protected PDF", systemImage: "lock.doc")
                    SecureField("PDF password", text: $password).textFieldStyle(.roundedBorder)
                    if incorrect { Text("That password didn't unlock this PDF.").foregroundStyle(.secondary) }
                    Button("Unlock") {
                        if document?.unlock(withPassword: password) == true { locked = false; password = ""; ready(document) }
                        else { incorrect = true }
                    }.buttonStyle(.borderedProminent)
                }.padding().frame(maxWidth: 400).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let document { PDFReviewSurface(document: document, spreads: spreads, pageChanged: pageChanged) }
            else { ProgressView() }
        }
        .task(id: revision) {
            let targetURL = url
            let loaded = await Task.detached(priority: .userInitiated) {
                PDFDocument(url: targetURL)
            }.value
            guard !Task.isCancelled else { return }
            document = loaded; locked = loaded?.isLocked == true
            password = ""; incorrect = false
            ready(locked ? nil : loaded)
        }
    }
}

/// PDFKit supplies native pinch zoom, page scrolling and selection.
private struct PDFReviewSurface: UIViewRepresentable {
    let document: PDFDocument
    var spreads = false
    let pageChanged: (Int, Int) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(pageChanged) }
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true; view.displayMode = .singlePageContinuous; view.displayDirection = .vertical
        view.backgroundColor = .systemBackground
        context.coordinator.observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak view, weak coordinator = context.coordinator] _ in
            if let view { coordinator?.report(view) }
        }
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {
        let mode: PDFDisplayMode = spreads ? .twoUpContinuous : .singlePageContinuous
        if view.displayMode != mode || view.displaysAsBook != spreads {
            let page = view.currentPage
            view.displayMode = mode
            view.displaysAsBook = spreads   // the cover alone, then facing pages
            view.autoScales = true
            if let page { view.go(to: page) }
        }
        guard view.document !== document else { return }
        view.document = document
        DispatchQueue.main.async { context.coordinator.report(view) }
    }
    final class Coordinator {
        var observer: NSObjectProtocol?
        let callback: (Int, Int) -> Void
        init(_ callback: @escaping (Int, Int) -> Void) { self.callback = callback }
        func report(_ view: PDFView) {
            guard let document = view.document, let page = view.currentPage else { return }
            callback(document.index(for: page), document.pageCount)
        }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}

private struct FileExportPicker: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    func makeCoordinator() -> Coordinator { Coordinator { dismiss() } }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finished: () -> Void
        init(_ finished: @escaping () -> Void) { self.finished = finished }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finished() }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished() }
    }
}
struct FileShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Keep PDF review and its offline library separate from temporary downloads.
struct MobileLinkedFileViewer: View {
    let file: Companion.File
    let chat: UUID

    var body: some View {
        if file.mediaType == "application/pdf" || (file.name as NSString).pathExtension.lowercased() == "pdf" {
            MobilePDFViewer(file: file, chat: chat)
        } else if let report = file.report {
            MobileReportViewer(id: report, title: file.name)
        } else {
            LinkedFileDownload(file: file, chat: chat)
        }
    }
}

/// Each presentation owns a private directory, even for same-named files in different chats.
private final class DownloadedFile: Sendable {
    let url: URL

    init(_ source: URL, name: String) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let leaf = (name as NSString).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("/") else {
            throw MobileError(message: "Invalid file name.")
        }
        url = folder.appendingPathComponent(leaf)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try fm.moveItem(at: source, to: url)
        } catch {
            try? fm.removeItem(at: folder)
            throw MobileError(message: "Couldn’t save this download. Check the available storage on your device.")
        }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private struct LinkedFileDownload: View {
    let file: Companion.File
    let chat: UUID
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var downloaded: DownloadedFile?
    @State private var problem: String?
    @State private var attempt = 0
    @State private var progress: Double?
    @State private var exporting = false
    @State private var sharing = false

    var body: some View {
        NavigationStack {
            Group {
                if let downloaded {
                    preview(downloaded.url)
                } else if let problem {
                    VStack(spacing: 16) {
                        Text(problem).multilineTextAlignment(.center)
                        Button("Try Again") { attempt += 1 }
                    }.padding()
                } else {
                    VStack(spacing: 12) {
                        ProgressView(value: progress)
                        Text("Downloading from Mac…").foregroundStyle(.secondary)
                    }.padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(downloaded == nil && problem == nil ? "Cancel" : "Done") { dismiss() }
                }
                if downloaded != nil {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button { exporting = true } label: { Label("Save to Files", systemImage: "folder.badge.plus") }
                            .accessibilityIdentifier("linked-file-save")
                        Spacer()
                        Button { sharing = true } label: { Label("Share", systemImage: "square.and.arrow.up") }
                            .accessibilityIdentifier("linked-file-share")
                    }
                }
            }
            .sheet(isPresented: $exporting) { if let downloaded { FileExportPicker(url: downloaded.url) } }
            .sheet(isPresented: $sharing) { if let downloaded { FileShareSheet(url: downloaded.url) } }
        }
        .task(id: attempt) {
            guard downloaded == nil else { return }
            problem = nil
            progress = nil
            do {
                let name = file.name
                let result = try await store.downloadFile(file, in: chat) { received, total in
                    if total > 0 { progress = min(1, Double(received) / Double(total)) }
                } consume: { try DownloadedFile($0, name: name) }
                try Task.checkCancellation()
                downloaded = result
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private func preview(_ url: URL) -> some View {
        let ext = url.pathExtension.lowercased()
        if ["html", "htm", "svg", "gif"].contains(ext) {
            LinkedWebPreview(url: url)
        } else if ext != "zip", QLPreviewController.canPreview(url as NSURL) {
            LinkedQuickLook(url: url).accessibilityIdentifier("linked-file-preview")
        } else {
            VStack(spacing: 12) {
                Image(systemName: ext == "zip" ? "doc.zipper" : "doc").font(.largeTitle)
                Text(file.name).font(.headline).multilineTextAlignment(.center)
                if let bytes = file.byteCount {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).foregroundStyle(.secondary)
                }
                Button("Save to Files") { exporting = true }.buttonStyle(.borderedProminent)
            }.padding()
        }
    }
}

private struct LinkedQuickLook: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Source { Source(url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Source: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

private struct LinkedWebPreview: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        // A standalone document, with no access to the authenticated session or sibling files.
        view.loadFileURL(url, allowingReadAccessTo: url)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
