import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Serves a local HTML file and its site assets over a custom scheme (`chatterbox-preview://local/...`)
/// so root-relative paths (`/style.css`, `/app.js`, `/icons/...`), relative paths (`../...`),
/// ES modules, and same-origin `fetch()` work the way they do on a dev server instead of failing
/// under `file://` (where `/style.css` points at the Mac's root directory `/`).
@MainActor
final class LocalPreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "chatterbox-preview"
    static let host = "local"

    private static let webRootNames: Set<String> = [
        "public", "dist", "build", "www", "site", "out", "docs", "web", "static",
    ]

    private(set) var rootDirectory: URL?

    /// Configures the handler for `fileURL` and returns the custom-scheme URL to load in `WKWebView`.
    func previewURL(for fileURL: URL) -> URL? {
        let resolvedFile = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        let root = Self.rootDirectory(for: resolvedFile)
        rootDirectory = root

        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard resolvedFile.path.hasPrefix(rootPrefix) else { return nil }
        let relativePath = String(resolvedFile.path.dropFirst(rootPrefix.count))

        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        components.path = "/" + relativePath
        return components.url
    }

    /// Maps a `chatterbox-preview://local/...` URL back to a canonical local file inside `rootDirectory`.
    func fileURL(for requestURL: URL) -> URL? {
        guard requestURL.scheme == Self.scheme, let root = rootDirectory else { return nil }
        var relative = requestURL.path
        while relative.hasPrefix("/") { relative.removeFirst() }
        var candidate = relative.isEmpty ? root : root.appendingPathComponent(relative)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
            candidate = candidate.appendingPathComponent("index.html")
        }
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard resolved.path == root.path || resolved.path.hasPrefix(rootPrefix) else { return nil }
        return resolved
    }

    /// Picks the folder `/` resolves to: the file's own folder, or a nearby enclosing web-root
    /// directory (`public`, `dist`, etc.) within 3 levels inside the same project.
    static func rootDirectory(for resolvedFile: URL) -> URL {
        let parent = resolvedFile.deletingLastPathComponent()
        if webRootNames.contains(parent.lastPathComponent.lowercased()) {
            return parent
        }
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
        var dir = parent
        for _ in 0..<3 {
            if dir.path == "/" || dir.path == home { break }
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) { break }
            let up = dir.deletingLastPathComponent()
            if up.path == dir.path || up.path == "/" || up.path == home { break }
            if webRootNames.contains(up.lastPathComponent.lowercased()) {
                return up
            }
            dir = up
        }
        return parent
    }

    static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs", "cjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "webmanifest": return "application/manifest+json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "xml": return "application/xml; charset=utf-8"
        case "txt", "md", "csv": return "text/plain; charset=utf-8"
        case "wasm": return "application/wasm"
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "pdf": return "application/pdf"
        default:
            return UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let requestURL = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        guard let target = fileURL(for: requestURL),
              let data = try? Data(contentsOf: target) else {
            let response = HTTPURLResponse(
                url: requestURL,
                statusCode: 404,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/plain; charset=utf-8",
                    "Content-Length": "0",
                    "Cache-Control": "no-store",
                    "Access-Control-Allow-Origin": "*",
                ]
            )!
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didFinish()
            return
        }
        let response = HTTPURLResponse(
            url: requestURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": Self.mimeType(for: target),
                "Content-Length": "\(data.count)",
                "Cache-Control": "no-store",
                "Access-Control-Allow-Origin": "*",
            ]
        )!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        // Responses are served synchronously in start(_:), so nothing is left in flight.
    }
}

/// What a preview shows: markup from a code block, or a file an agent wrote.
enum PreviewSource: Hashable {
    case html(String)
    case svg(String)
    case file(URL)
}

/// Bounds the number of simultaneously live inline WKWebViews in the Mac app so long
/// prototype threads don't accumulate dozens of WebContent processes. Offscreen previews
/// are evicted first (preserving their measured height placeholder) and reload automatically
/// when scrolled back into view or clicked.
@MainActor
private final class LivePreviewPool {
    static let shared = LivePreviewPool()
    static let maxLive = 6

    private struct Entry {
        let id: UUID
        var offscreen: Bool
        let evict: () -> Void
    }

    private var entries: [Entry] = []

    func activate(_ id: UUID, evict: @escaping () -> Void) {
        entries.removeAll { $0.id == id }
        entries.append(Entry(id: id, offscreen: false, evict: evict))
        enforceLimit(protecting: id)
    }

    func markOffscreen(_ id: UUID) {
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].offscreen = true
        }
    }

    func deactivate(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    private func enforceLimit(protecting currentID: UUID) {
        while entries.count > Self.maxLive {
            let victimIndex = entries.firstIndex(where: { $0.id != currentID && $0.offscreen })
                ?? entries.firstIndex(where: { $0.id != currentID })
            guard let victimIndex else { break }
            let victim = entries.remove(at: victimIndex)
            victim.evict()
        }
    }
}

/// A live, sandboxed preview of HTML or SVG inside a reply. It sizes itself to its content
/// (up to a cap), keeps no cookies or storage, opens links in the browser, and can be
/// captured as an image for review.
struct HTMLPreview: View {
    let source: PreviewSource
    var maxHeight: CGFloat = 640
    @Environment(\.reviewImage) private var review
    @Environment(AppModel.self) private var model: AppModel?
    @State private var height: CGFloat
    @State private var width: CGFloat = 640
    @State private var snapshotter = Snapshotter()
    /// The web view is made once the chat has settled (see `body`), not while it's opening.
    @State private var live = false
    @State private var evicted = false
    @State private var poolID = UUID()

    /// Heights previews last reported, so switching back to a chat reserves the same room.
    @MainActor private static var knownHeights: [PreviewSource: CGFloat] = [:]
    /// How long after appearing a preview starts loading, staggered so several don't all
    /// start in the same frame.
    @MainActor private static var stagger = 0

    init(source: PreviewSource, maxHeight: CGFloat = 640) {
        self.source = source
        self.maxHeight = maxHeight
        _height = State(initialValue: Self.knownHeights[source] ?? 160)
    }

    /// Pages get at least a 16:9 frame so full-window layouts have room; SVGs size to their drawing.
    private var isPage: Bool {
        switch source {
        case .html: return true
        case .svg: return false
        case .file(let url): return url.pathExtension.lowercased() != "svg"
        }
    }

    private var frameHeight: CGFloat {
        let content = min(max(height, 40), max(maxHeight, width * 9 / 16))
        return isPage ? max(content, width * 9 / 16) : content
    }

    var body: some View {
        Group {
            if live {
                WebPreview(source: source, height: $height, snapshotter: snapshotter)
            } else {
                // Same frame as the preview will have, so nothing moves when it arrives.
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04))
                    if evicted {
                        Button { activatePreview() } label: {
                            Label("Reload preview", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
            .frame(maxWidth: .infinity)
            .frame(height: frameHeight)
            .task(id: source) {
                // A chat switch lays out every row at once; making a WKWebView for each preview
                // then is most of what a preview-heavy chat costs to open. Wait for it to settle.
                Self.stagger = (Self.stagger + 1) % 4
                try? await Task.sleep(for: .milliseconds(250 + Self.stagger * 60))
                guard !Task.isCancelled else { return }
                activatePreview()
            }
            .onAppear {
                if evicted { activatePreview() }
            }
            .onDisappear {
                LivePreviewPool.shared.markOffscreen(poolID)
            }
            .onChange(of: source) { _, _ in
                LivePreviewPool.shared.deactivate(poolID)
                live = false
                evicted = false
            }
            .onChange(of: height) { _, new in
                if Self.knownHeights.count > 500 { Self.knownHeights.removeAll() }
                Self.knownHeights[source] = new
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 4) {
                    Button { capture() } label: { Label("Review", systemImage: "pencil.and.scribble") }
                        .help("Capture this preview and mark it up")
                    if case .file(let url) = source {
                        if let model, let doodle = Doodles.shared.entry(at: url) {
                            Button {
                                Doodles.shared.open = .init(id: doodle.id)
                                model.showingDoodles = true
                            } label: { Label("Open in Doodles", systemImage: "scribble.variable") }
                                .help("Open it full size in Doodles, with its versions")
                        }
                        Button { NSWorkspace.shared.open(url) } label: { Label("Open", systemImage: "safari") }
                            .help("Open \(url.lastPathComponent) in your browser")
                    }
                }
                .labelStyle(.titleAndIcon)
                .font(.caption.weight(.medium))
                .buttonStyle(.plain)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(6)
            }
    }

    private func activatePreview() {
        evicted = false
        live = true
        let id = poolID
        LivePreviewPool.shared.activate(id) {
            live = false
            evicted = true
        }
    }

    private func capture() {
        snapshotter.capture { image in
            guard let image, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]),
                  let attachment = try? Attachments.importImageData(png, name: "Preview") else { return }
            review.open(attachment)
        }
    }
}

/// Lets the SwiftUI view ask its web view for a snapshot.
@MainActor
final class Snapshotter {
    weak var webView: WKWebView?

    func capture(_ done: @escaping (NSImage?) -> Void) {
        guard let webView else { return done(nil) }
        let config = WKSnapshotConfiguration()
        webView.takeSnapshot(with: config) { image, _ in done(image) }
    }
}

private struct WebPreview: NSViewRepresentable {
    let source: PreviewSource
    @Binding var height: CGFloat
    let snapshotter: Snapshotter

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    func makeNSView(context: Context) -> PreviewContainer {
        let config = WKWebViewConfiguration()
        // Nothing persists between previews, and nothing is shared with the user's browser.
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: LocalPreviewSchemeHandler.scheme)
        config.userContentController.add(context.coordinator, name: "size")
        config.userContentController.addUserScript(WKUserScript(source: Self.sizeReporter, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        snapshotter.webView = webView
        load(into: webView, coordinator: context.coordinator)
        return PreviewContainer(webView: webView)
    }

    func updateNSView(_ container: PreviewContainer, context: Context) {
        guard context.coordinator.loaded != source else { return }
        load(into: container.webView, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ container: PreviewContainer, coordinator: Coordinator) {
        let webView = container.webView
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "size")
    }

    /// Keep WebKit's remote layers and clipping inside an AppKit-owned layer tree.
    /// SwiftUI clipping a bare WKWebView in a scrolling transcript can invalidate the
    /// surrounding renderer on macOS 26, blanking the transcript and even sidebar rows.
    final class PreviewContainer: NSView {
        let webView: WKWebView

        init(webView: WKWebView) {
            self.webView = webView
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.white.cgColor
            layer?.cornerRadius = 8
            layer?.masksToBounds = true
            webView.frame = bounds
            webView.autoresizingMask = [.width, .height]
            addSubview(webView)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    private func load(into webView: WKWebView, coordinator: Coordinator) {
        coordinator.loaded = source
        switch source {
        case .html(let html):
            webView.loadHTMLString(html, baseURL: nil)
        case .svg(let svg):
            webView.loadHTMLString("""
            <!doctype html><html><head><meta name="viewport" content="width=device-width">
            <style>html,body{margin:0;padding:12px;display:flex;justify-content:center;background:#fff}svg{max-width:100%;height:auto}</style>
            </head><body>\(svg)</body></html>
            """, baseURL: nil)
        case .file(let url):
            // Serve through a local custom scheme so root-relative assets (/style.css, /app.js),
            // relative paths, ES modules, and same-origin fetches resolve against the page's site root.
            if let previewURL = coordinator.schemeHandler.previewURL(for: url) {
                webView.load(URLRequest(url: previewURL))
            } else {
                webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            }
        }
    }

    /// Reports the page's height now and whenever it changes.
    private static let sizeReporter = """
    (function () {
      function report() {
        var h = Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0);
        window.webkit.messageHandlers.size.postMessage(h);
      }
      report();
      if (window.ResizeObserver) { new ResizeObserver(report).observe(document.documentElement); }
      window.addEventListener('load', report);
    })();
    """

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var height: Binding<CGFloat>
        var loaded: PreviewSource?
        let schemeHandler = LocalPreviewSchemeHandler()

        init(height: Binding<CGFloat>) { self.height = height }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let value = message.body as? Double, value > 0 else { return }
            let new = CGFloat(value)
            if abs(new - height.wrappedValue) > 1 {
                DispatchQueue.main.async { self.height.wrappedValue = new }
            }
        }

        /// The first load stays in the preview; clicked links open in the default browser.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let url = action.request.url {
                if url.scheme == LocalPreviewSchemeHandler.scheme,
                   let current = webView.url,
                   url.host == current.host, url.path == current.path, url.fragment != nil {
                    decisionHandler(.allow)
                    return
                }
                let external = schemeHandler.fileURL(for: url) ?? url
                NSWorkspace.shared.open(external)
                decisionHandler(.cancel)
            } else if action.targetFrame == nil, let url = action.request.url {
                // target="_blank" and window.open.
                let external = schemeHandler.fileURL(for: url) ?? url
                NSWorkspace.shared.open(external)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }
}
