import AppKit
import PDFKit
import SwiftUI

extension Attachment {
    /// A PDF, attached (kind .pdf) or one of the session's files shown by reference.
    var isPDF: Bool { kind == .pdf || url.pathExtension.lowercased() == "pdf" }

    /// A session's PDF on disk, to comment on and to send along with the comments.
    static func pdf(_ url: URL) -> Attachment {
        Attachment(name: url.lastPathComponent, path: url.path, mediaType: "application/pdf", kind: .pdf)
    }
}

/// Opens an image (or a PDF, to comment on) from the chat in the review window. Set by ChatView.
struct ImageReviewAction {
    var open: (Attachment) -> Void = { NSWorkspace.shared.open($0.url) }
}

private struct ImageReviewKey: EnvironmentKey {
    static let defaultValue = ImageReviewAction()
}

extension EnvironmentValues {
    var reviewImage: ImageReviewAction {
        get { self[ImageReviewKey.self] }
        set { self[ImageReviewKey.self] = newValue }
    }
}

/// One numbered mark on an image, in 0–1 coordinates so it survives resizing.
/// A point mark has zero size.
struct ImageMark: Identifiable {
    var id = UUID()
    var rect: CGRect
    var comment = ""
    var isPoint: Bool { ReviewNotes.isPoint(rect) }

    /// The mark in words, for the message (`page` from 1, for a PDF).
    func note(page: Int? = nil) -> ReviewNotes.Mark { ReviewNotes.Mark(page: page, rect: rect, comment: comment) }
}

/// Points are normalized to the image, independent of the review window's size.
struct ImageStroke: Identifiable {
    var id = UUID()
    var points: [CGPoint]

    func path(in rect: CGRect, flipped: Bool = false) -> CGPath {
        let path = CGMutablePath()
        for (index, point) in points.enumerated() {
            let position = CGPoint(x: rect.minX + point.x * rect.width,
                                   y: rect.minY + (flipped ? 1 - point.y : point.y) * rect.height)
            if index == 0 { path.move(to: position) } else { path.addLine(to: position) }
        }
        return path
    }
}

enum ImageReviewTool: Hashable { case pen, notes }
private enum ImageReviewEdit: Equatable { case stroke(UUID), mark(UUID) }

/// Draw feedback on a copy of the image and send it, together with the original, to the chat.
/// A PDF is commented on the same way, page by page: Previous and Next turn its pages, and
/// Send covers every page with marks, as one marked-up copy each plus the PDF.
struct ImageReviewView: View {
    /// The image showing, or the PDF; Previous and Next move an image through the chat's others.
    @State private var attachment: Attachment
    /// The chat's images in order, for Previous and Next (empty: just this one).
    let gallery: [URL]
    let onSend: (_ text: String, _ attachments: [Attachment]) -> Void

    /// Feedback on Chatterbox itself: the result goes into the Chatterbox session's message
    /// box (to finish there) rather than straight to a session, so nothing is required here.
    var feedback = false
    /// Annotating an image or PDF already waiting in the composer: puts notes and marked-up
    /// copies back into the prompt instead of sending immediately.
    var addToPrompt = false

    /// The PDF under review, once read (or as handed over by the viewer, already unlocked).
    @State private var pdf: PDFDocument?
    /// The PDF page showing, from 0.
    @State private var page = 0

    init(attachment: Attachment, gallery: [URL] = [], initialTool: ImageReviewTool = .notes, feedback: Bool = false,
         addToPrompt: Bool = false, onSend: @escaping (_ text: String, _ attachments: [Attachment]) -> Void) {
        self.feedback = feedback
        self.addToPrompt = addToPrompt
        _attachment = State(initialValue: attachment)
        _tool = State(initialValue: initialTool)
        self.gallery = gallery
        self.onSend = onSend
    }

    /// Comments on a PDF, opening at `page` (from 0). Pass the document when it's already open,
    /// so a PDF unlocked in the viewer stays unlocked; otherwise it's read from the file.
    init(pdf attachment: Attachment, document: PDFDocument? = nil, page: Int = 0, initialTool: ImageReviewTool = .notes,
         addToPrompt: Bool = false, onSend: @escaping (_ text: String, _ attachments: [Attachment]) -> Void) {
        self.init(attachment: attachment, initialTool: initialTool, addToPrompt: addToPrompt, onSend: onSend)
        _pdf = State(initialValue: document)
        _page = State(initialValue: max(0, page))
    }

    /// Marks and notes made on other images (or PDF pages) while browsing, kept until the sheet
    /// closes. A PDF's overall note is one for the whole document, not one per page.
    @State private var drafts: [String: (marks: [ImageMark], strokes: [ImageStroke], edits: [ImageReviewEdit], overall: String)] = [:]
    @Environment(\.dismiss) private var dismiss

    @State private var image: NSImage?
    @State private var marks: [ImageMark] = []
    @State private var strokes: [ImageStroke] = []
    @State private var activePoints: [CGPoint] = []
    @State private var edits: [ImageReviewEdit] = []
    @State private var tool: ImageReviewTool
    @State private var dragRect: CGRect?
    @State private var overall = ""
    /// Cancel (or Esc) with notes not sent yet: asking before they're thrown away.
    @State private var confirmingDiscard = false
    @State private var error: String?
    @FocusState private var focusedMark: UUID?
    /// Zoom (1 = fitted to the window, up to 8×) and where the zoomed picture is moved to.
    /// Marks and strokes are kept in the picture's own 0–1 coordinates, so they zoom with it.
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    /// The canvas in its window's coordinates, for two-finger scrolling over it.
    @State private var canvasFrame: CGRect = .zero
    @State private var canvasSize: CGSize = .zero
    @State private var scrollMonitor: Any?

    private let markColor = Color.orange

    var body: some View {
        HStack(spacing: 0) {
            canvas
                .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.85))
                .overlay { browseButtons }
            Divider()
            sidebar.frame(width: 280)
        }
        .frame(minWidth: 900, minHeight: 600)
        .task(id: draftKey) { await load() }
        // Another image or page starts fitted.
        .onChange(of: draftKey) { zoom = 1; pan = .zero }
        .onAppear { startScrollPanning() }
        .onDisappear { if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }; scrollMonitor = nil }
    }

    /// The picture to mark up: the image file, or the PDF page drawn as one.
    @MainActor private func load() async {
        let url = attachment.url
        if !attachment.isPDF {
            let loaded = await Task.detached(priority: .userInitiated) { NSImage(contentsOf: url) }.value
            guard !Task.isCancelled else { return }
            image = loaded
            return
        }
        if pdf == nil {
            let loadedDoc = await Task.detached(priority: .userInitiated) { () -> PDFDocument? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return PDFDocument(data: data)
            }.value
            guard !Task.isCancelled else { return }
            pdf = loadedDoc
        }
        guard let pdf else { error = "This file isn't a readable PDF."; return }
        guard !pdf.isLocked else { error = "This PDF is locked. Open it in the viewer, unlock it, then comment."; return }
        guard pdf.pageCount > 0 else { error = "This PDF has no pages."; return }
        // Past the end (the PDF got shorter): show its last page, which runs this again.
        guard let shown = pdf.page(at: page), page < pdf.pageCount else { page = pdf.pageCount - 1; return }
        let rendered = await Task.detached(priority: .userInitiated) { Self.render(shown) }.value
        guard !Task.isCancelled else { return }
        image = rendered
    }

    // MARK: - Browsing

    /// Where Previous and Next stand: the PDF page, or this image among the chat's.
    private var position: Int? {
        attachment.isPDF ? pdf.map { _ in page } : gallery.firstIndex { $0.path == attachment.path }
    }
    private var count: Int { attachment.isPDF ? pdf?.pageCount ?? 0 : gallery.count }
    private var noun: String { attachment.isPDF ? "page" : "image" }
    /// Each image, or each PDF page, keeps its own marks.
    private var draftKey: String { attachment.isPDF ? Self.pageKey(page) : attachment.path }
    private static func pageKey(_ page: Int) -> String { "page \(page)" }

    /// Moves to the previous (-1) or next (+1) image in the chat, or page of the PDF,
    /// keeping each one's marks.
    private func step(_ offset: Int) {
        guard let position, (0..<count).contains(position + offset) else { return }
        drafts[draftKey] = (marks, strokes, edits, overall)
        if attachment.isPDF {
            page = position + offset
        } else {
            let url = gallery[position + offset]
            attachment = Attachment(name: url.lastPathComponent, path: url.path,
                                    mediaType: "image/" + url.pathExtension.lowercased(), kind: .image)
        }
        let draft = drafts[draftKey]
        marks = draft?.marks ?? []
        strokes = draft?.strokes ?? []
        edits = draft?.edits ?? []
        activePoints = []
        dragRect = nil
        // A PDF has one overall note; each image has its own.
        if !attachment.isPDF { overall = draft?.overall ?? "" }
        error = nil
        image = nil
    }

    /// The PDF's other pages with marks or drawing, from 1, which Send includes too.
    private var otherMarkedPages: [Int] {
        guard attachment.isPDF else { return [] }
        return (0..<count).filter { index in
            index != page && drafts[Self.pageKey(index)].map { !$0.marks.isEmpty || !$0.strokes.isEmpty } == true
        }.map { $0 + 1 }
    }

    @ViewBuilder private var browseButtons: some View {
        if let position, count > 1 {
            HStack {
                // ⌘[ and ⌘], not bare arrows: those move the cursor in the note fields.
                browseButton("chevron.left", "Previous \(noun) (⌘[)", enabled: position > 0) { step(-1) }
                    .keyboardShortcut("[", modifiers: .command)
                Spacer()
                browseButton("chevron.right", "Next \(noun) (⌘])", enabled: position < count - 1) { step(1) }
                    .keyboardShortcut("]", modifiers: .command)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                Text(attachment.isPDF ? "Page \(position + 1) of \(count)" : "\(position + 1) of \(count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.55)))
                    .padding(.bottom, 14)
                    .allowsHitTesting(false)
            }
        }
    }

    private func browseButton(_ symbol: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
                .frame(width: 40, height: 40)
                .background(Circle().fill(.black.opacity(0.55)))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.25)
        .disabled(!enabled)
        .help(label)
        .accessibilityLabel(label)
    }

    // MARK: - Image and marks

    private var canvas: some View {
        GeometryReader { geo in
            if let image {
                let fitted = zoomed(fittedRect(image.size, in: geo.size), in: geo.size)
                ZStack(alignment: .topLeading) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fitted.width, height: fitted.height)
                        .offset(x: fitted.minX, y: fitted.minY)
                    ZStack(alignment: .topLeading) {
                        ForEach(strokes) { stroke in
                            strokeView(stroke, size: fitted.size)
                        }
                        if !activePoints.isEmpty {
                            strokeView(ImageStroke(points: activePoints), size: fitted.size)
                        }
                    }
                    .frame(width: fitted.width, height: fitted.height)
                    .clipped()
                    .offset(x: fitted.minX, y: fitted.minY)
                    .allowsHitTesting(false)
                    ForEach(Array(marks.enumerated()), id: \.element.id) { index, mark in
                        markView(index + 1, mark.rect, in: fitted, highlighted: focusedMark == mark.id)
                    }
                    if let dragRect {
                        Rectangle()
                            .strokeBorder(markColor, style: StrokeStyle(lineWidth: 2, dash: [5]))
                            .frame(width: dragRect.width * fitted.width, height: dragRect.height * fitted.height)
                            .offset(x: fitted.minX + dragRect.minX * fitted.width, y: fitted.minY + dragRect.minY * fitted.height)
                    }
                }
                // The whole canvas takes clicks. The picture is moved into place by offsets,
                // which don't move a view's frame: sized to the picture alone, the clickable
                // area stayed at the left and missed the picture's right side.
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .clipped()
                .contentShape(Rectangle())
                .overlay(alignment: .bottomTrailing) { zoomControls.padding(12) }
                .onAppear { canvasSize = geo.size }
                .onChange(of: geo.size) { _, size in canvasSize = size; clampPan() }
                .background(GeometryReader { inner in
                    Color.clear
                        .onAppear { canvasFrame = inner.frame(in: .global) }
                        .onChange(of: inner.frame(in: .global)) { _, frame in canvasFrame = frame }
                })
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard fitted.contains(value.startLocation) else { return }
                            let start = normalized(value.startLocation, in: fitted)
                            let end = normalized(value.location, in: fitted)
                            if tool == .pen {
                                if activePoints.isEmpty { activePoints = [start] }
                                if let last = activePoints.last, hypot(end.x - last.x, end.y - last.y) > 0.001 {
                                    activePoints.append(end)
                                }
                                return
                            }
                            dragRect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                              width: abs(end.x - start.x), height: abs(end.y - start.y))
                        }
                        .onEnded { value in
                            let start = normalized(value.startLocation, in: fitted)
                            let end = normalized(value.location, in: fitted)
                            dragRect = nil
                            // Clicks outside the picture don't make marks.
                            guard fitted.contains(value.startLocation) else { return }
                            if tool == .pen {
                                var points = activePoints.isEmpty ? [start] : activePoints
                                if points.last != end { points.append(end) }
                                let stroke = ImageStroke(points: points)
                                strokes.append(stroke)
                                edits.append(.stroke(stroke.id))
                                activePoints = []
                                return
                            }
                            let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                              width: abs(end.x - start.x), height: abs(end.y - start.y))
                            let mark = ImageMark(rect: rect.width < 0.01 && rect.height < 0.01
                                                 ? CGRect(origin: start, size: .zero) : rect)
                            marks.append(mark)
                            edits.append(.mark(mark.id))
                            focusedMark = mark.id
                        }
                )
            } else if let error {
                Text(error).foregroundStyle(.white.opacity(0.8)).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
    }

    private func strokeView(_ stroke: ImageStroke, size: CGSize) -> some View {
        let width = max(size.width, size.height) * 0.004
        return Group {
            if stroke.points.count == 1, let point = stroke.points.first {
                Path(ellipseIn: CGRect(x: point.x * size.width - width / 2, y: point.y * size.height - width / 2,
                                       width: width, height: width))
                    .fill(markColor)
            } else {
                Path(stroke.path(in: CGRect(origin: .zero, size: size)))
                    .stroke(markColor, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private func markView(_ number: Int, _ rect: CGRect, in fitted: CGRect, highlighted: Bool) -> some View {
        let origin = CGPoint(x: fitted.minX + rect.minX * fitted.width, y: fitted.minY + rect.minY * fitted.height)
        let size = CGSize(width: rect.width * fitted.width, height: rect.height * fitted.height)
        let isPoint = rect.width < 0.01 && rect.height < 0.01
        return ZStack(alignment: .topLeading) {
            if !isPoint {
                Rectangle()
                    .strokeBorder(markColor, lineWidth: highlighted ? 3 : 2)
                    .background(markColor.opacity(highlighted ? 0.15 : 0.06))
                    .frame(width: size.width, height: size.height)
                    .offset(x: origin.x, y: origin.y)
            }
            Text("\(number)")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(markColor))
                .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                .offset(x: origin.x - 11, y: origin.y - 11)
        }
        .allowsHitTesting(false)
    }

    // MARK: - Notes

    /// Notes, drawing or an overall note not sent yet, here or on another page.
    private var hasUnsentWork: Bool {
        !marks.isEmpty || !strokes.isEmpty || !otherMarkedPages.isEmpty
            || !overall.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(attachment.name).font(.headline).lineLimit(1).truncationMode(.middle)
            // Numbered notes are how a review is made; the pen is an extra on top, switched on
            // for a while to draw, then off again (Shelby, 2026-11-19).
            HStack(spacing: 8) {
                Label("Numbered notes", systemImage: "number.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tool == .notes ? Color.primary : Color.secondary)
                Spacer(minLength: 4)
                Toggle(isOn: Binding(get: { tool == .pen }, set: { tool = $0 ? .pen : .notes })) {
                    Label("Pen", systemImage: "pencil.tip")
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .help(tool == .pen ? "Drawing with the pen: click to go back to notes" : "Draw on top with the pen")
                .accessibilityLabel("Pen")
            }
            Text(tool == .pen ? "Drag on the \(noun) to draw. Turn the pen off to add notes again." : "Click a spot, or drag to mark an area, and add a note for it.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(action: undo) { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .disabled(edits.isEmpty)
                    .accessibilityLabel("Undo annotation")
                Spacer()
                Menu("More") {
                    if !attachment.isPDF { Button("Copy Image") { ImageClipboard.copy(attachment.url) } }
                    Button("Open in Preview") { NSWorkspace.shared.open(attachment.url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([attachment.url]) }
                    Button("Clear Annotations") { marks.removeAll(); strokes.removeAll(); edits.removeAll() }
                }
                .fixedSize()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(marks.enumerated()), id: \.element.id) { index, mark in
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(index + 1)")
                                .font(.caption.weight(.bold)).foregroundStyle(.white)
                                .frame(width: 20, height: 20).background(Circle().fill(markColor))
                            TextField("What should change here?", text: $marks[index].comment, axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                                .lineLimit(1...4)
                                .focused($focusedMark, equals: mark.id)
                            Button {
                                marks.removeAll { $0.id == mark.id }
                                edits.removeAll { $0 == .mark(mark.id) }
                            } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove mark")
                        }
                    }
                    if marks.isEmpty && strokes.isEmpty {
                        Text(attachment.isPDF ? "No comments on this page yet." : "No annotations yet.")
                            .font(.callout).foregroundStyle(.tertiary)
                    }
                    let others = otherMarkedPages
                    if !others.isEmpty {
                        Text("Also marked: page\(others.count == 1 ? "" : "s") \(others.map(String.init).joined(separator: ", ")). Send includes every marked page.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Text(feedback ? "What's wrong, or what should change?" : "Overall note").font(.caption).foregroundStyle(.secondary)
            TextField(feedback ? "Optional: you can keep typing in the session" : "Optional", text: $overall, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)

            if let error { Text(error).font(.caption).foregroundStyle(.orange) }

            HStack {
                Spacer()
                // Esc too: closing without sending throws the notes away, so it asks first.
                Button("Cancel") { if hasUnsentWork { confirmingDiscard = true } else { dismiss() } }
                    .keyboardShortcut(.cancelAction)
                Button(feedback ? "Add to Chatterbox Session" : addToPrompt ? "Add to Prompt" : "Send to Session") { send() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(image == nil || (!feedback && marks.isEmpty && strokes.isEmpty && otherMarkedPages.isEmpty
                                               && overall.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(16)
        .confirmationDialog("Discard your notes?", isPresented: $confirmingDiscard) {
            Button("Discard Notes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("They haven't been sent. Closing now deletes them.")
        }
    }

    // MARK: - Sending

    private func undo() {
        guard let edit = edits.popLast() else { return }
        switch edit {
        case .stroke(let id): strokes.removeAll { $0.id == id }
        case .mark(let id): marks.removeAll { $0.id == id }
        }
    }

    private func send() {
        guard let image else { return }
        if attachment.isPDF, let pdf { return sendPDF(pdf, showing: image) }
        var attachments = [attachment]
        let hasAnnotations = !marks.isEmpty || !strokes.isEmpty
        if hasAnnotations {
            do {
                attachments.insert(try Attachments.importImageData(Self.annotated(image, marks: marks, strokes: strokes), name: "Marked up \((attachment.name as NSString).deletingPathExtension)"), at: 0)
            } catch {
                self.error = "Couldn't draw the marks: \(error.localizedDescription)"
                return
            }
        }
        if let warning = Attachments.usage(attachments).warning {
            Attachments.remove(attachments.filter { $0.id != attachment.id })
            error = warning
            return
        }
        onSend(message(marks.map { $0.note() }, drawn: hasAnnotations), attachments)
        dismiss()
    }

    /// One message for the whole PDF: a marked-up copy of each page with marks or drawing,
    /// in page order, then the PDF itself.
    private func sendPDF(_ pdf: PDFDocument, showing current: NSImage) {
        drafts[draftKey] = (marks, strokes, edits, overall)
        let stem = (attachment.name as NSString).deletingPathExtension
        var notes: [ReviewNotes.Mark] = []
        var pages: [Int] = []
        var attachments: [Attachment] = []
        for index in 0..<pdf.pageCount {
            guard let draft = drafts[Self.pageKey(index)], !draft.marks.isEmpty || !draft.strokes.isEmpty,
                  let picture = index == page ? current : pdf.page(at: index).map({ Self.render($0) }) else { continue }
            do {
                attachments.append(try Attachments.importImageData(Self.annotated(picture, marks: draft.marks, strokes: draft.strokes),
                                                                   name: "Marked up \(stem) page \(index + 1)"))
            } catch {
                self.error = "Couldn't draw the marks on page \(index + 1): \(error.localizedDescription)"
                return
            }
            pages.append(index + 1)
            notes += draft.marks.map { $0.note(page: index + 1) }
        }
        attachments.append(attachment)
        if let warning = Attachments.usage(attachments).warning {
            Attachments.remove(attachments.filter { $0.id != attachment.id })
            error = warning
            return
        }
        onSend(message(notes, drawn: !pages.isEmpty, attachedPages: pages), attachments)
        dismiss()
    }

    /// The message, in ReviewNotes' words. ReviewNotes explains the marked-up copies only when
    /// they carry numbered marks, so a drawing alone gets the same heading here.
    private func message(_ notes: [ReviewNotes.Mark], drawn: Bool, attachedPages: [Int] = []) -> String {
        ReviewNotes.message(file: attachment.name, marks: notes, overall: overall, attachedPages: attachedPages, drawn: drawn)
    }

    /// A PDF page as a picture 2000 pixels on its long side, white behind: what the review
    /// shows, and what a page's marked-up copy is drawn on. Follows the page's rotation and crop.
    nonisolated static func render(_ page: PDFPage, longSide: CGFloat = 2000) -> NSImage {
        let box = page.bounds(for: .cropBox)
        let size = page.rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let scale = longSide / max(size.width, size.height, 1)
        let width = max(1, Int((size.width * scale).rounded())), height = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return NSImage() }
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / max(size.width, 1), y: CGFloat(height) / max(size.height, 1))
        // drawWithBox handles the page's rotation and the crop box's origin by itself.
        page.draw(with: .cropBox, to: context)
        guard let picture = context.makeImage() else { return NSImage() }
        // A bitmap rep, which reports its true pixels to annotated(); NSImage(cgImage:size:)
        // reports them at the screen's scale, doubling the marked-up copy.
        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(NSBitmapImageRep(cgImage: picture))
        return image
    }

    /// The image at full size with pen strokes and numbered marks drawn on it, as PNG data.
    static func annotated(_ image: NSImage, marks: [ImageMark], strokes: [ImageStroke] = []) -> Data {
        let size = image.representations.first.map { CGSize(width: $0.pixelsWide, height: $0.pixelsHigh) } ?? image.size
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: CGRect(origin: .zero, size: size))
        let scale = max(size.width, size.height) / 1000
        let orange = NSColor.systemOrange
        if let context = NSGraphicsContext.current?.cgContext {
            context.saveGState()
            context.clip(to: CGRect(origin: .zero, size: size))
            context.setStrokeColor(orange.cgColor)
            context.setFillColor(orange.cgColor)
            context.setLineWidth(4 * scale)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            for stroke in strokes {
                if stroke.points.count == 1, let point = stroke.points.first {
                    context.fillEllipse(in: CGRect(x: point.x * size.width - 2 * scale,
                                                   y: (1 - point.y) * size.height - 2 * scale,
                                                   width: 4 * scale, height: 4 * scale))
                } else {
                    context.addPath(stroke.path(in: CGRect(origin: .zero, size: size), flipped: true))
                    context.strokePath()
                }
            }
            context.restoreGState()
        }
        for (index, mark) in marks.enumerated() {
            // Flip: marks use a top-left origin, AppKit drawing uses bottom-left.
            let rect = CGRect(x: mark.rect.minX * size.width, y: (1 - mark.rect.maxY) * size.height,
                              width: mark.rect.width * size.width, height: mark.rect.height * size.height)
            if !mark.isPoint {
                orange.withAlphaComponent(0.12).setFill()
                NSBezierPath(rect: rect).fill()
                orange.setStroke()
                let border = NSBezierPath(rect: rect)
                border.lineWidth = 4 * scale
                border.stroke()
            }
            let radius = 24 * scale
            let center = CGPoint(x: rect.minX, y: rect.maxY)
            let badge = NSBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            orange.setFill()
            badge.fill()
            NSColor.white.setStroke()
            badge.lineWidth = 2.5 * scale
            badge.stroke()
            let label = NSAttributedString(string: "\(index + 1)", attributes: [
                .font: NSFont.boldSystemFont(ofSize: 26 * scale), .foregroundColor: NSColor.white,
            ])
            let labelSize = label.size()
            label.draw(at: CGPoint(x: center.x - labelSize.width / 2, y: center.y - labelSize.height / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    // MARK: - Geometry

    private func fittedRect(_ imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    private func normalized(_ point: CGPoint, in fitted: CGRect) -> CGPoint {
        CGPoint(x: min(max((point.x - fitted.minX) / fitted.width, 0), 1),
                y: min(max((point.y - fitted.minY) / fitted.height, 0), 1))
    }
}

// MARK: - Zoom

extension ImageReviewView {
    static let zoomRange: ClosedRange<CGFloat> = 1...8

    /// The fitted picture at the current zoom, centered and moved by `pan`.
    fileprivate func zoomed(_ fitted: CGRect, in size: CGSize) -> CGRect {
        guard zoom != 1 || pan != .zero else { return fitted }
        let width = fitted.width * zoom, height = fitted.height * zoom
        return CGRect(x: (size.width - width) / 2 + pan.width, y: (size.height - height) / 2 + pan.height,
                      width: width, height: height)
    }

    fileprivate func setZoom(_ value: CGFloat) {
        let old = zoom
        zoom = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, value))
        // Keep the middle of what's showing in the middle.
        if old > 0 { pan = CGSize(width: pan.width * zoom / old, height: pan.height * zoom / old) }
        if zoom == 1 { pan = .zero }
        clampPan()
    }

    /// The picture never slides off: zoomed past the window, its edges stay at or beyond the
    /// window's; smaller than it, it stays centered.
    fileprivate func clampPan() {
        guard let image, canvasSize.width > 0 else { return }
        let fitted = fittedRect(image.size, in: canvasSize)
        let spareX = max(0, (fitted.width * zoom - canvasSize.width) / 2)
        let spareY = max(0, (fitted.height * zoom - canvasSize.height) / 2)
        pan = CGSize(width: min(spareX, max(-spareX, pan.width)), height: min(spareY, max(-spareY, pan.height)))
    }

    /// −, the zoom (click: fit), +; ⌘−, ⌘0 and ⌘+ (⌘= too) do the same.
    @ViewBuilder fileprivate var zoomControls: some View {
        HStack(spacing: 2) {
            Button { setZoom(zoom / 1.5) } label: { Image(systemName: "minus.magnifyingglass").frame(width: 26, height: 24) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(zoom <= Self.zoomRange.lowerBound)
                .help("Zoom out (⌘−)")
            Button { setZoom(1) } label: { Text("\(Int((zoom * 100).rounded()))%").monospacedDigit().frame(minWidth: 44, minHeight: 24) }
                .keyboardShortcut("0", modifiers: .command)
                .help("Fit to the window (⌘0)")
            Button { setZoom(zoom * 1.5) } label: { Image(systemName: "plus.magnifyingglass").frame(width: 26, height: 24) }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(zoom >= Self.zoomRange.upperBound)
                .help("Zoom in (⌘+). Pinch on the trackpad to zoom; scroll with two fingers to move around.")
            // ⌘+ typed with Shift.
            Button("") { setZoom(zoom * 1.5) }.keyboardShortcut("+", modifiers: .command).frame(width: 0, height: 0).opacity(0)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .background(.black.opacity(0.55), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Zoom")
    }

    /// Over the picture: pinching on the trackpad zooms, and two-finger scrolling moves the
    /// zoomed picture (the sidebar still scrolls). Watched as events, not gestures, so the
    /// canvas's click-and-drag for drawing and marking is left alone.
    fileprivate func startScrollPanning() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { event in
            guard let content = event.window?.contentView else { return event }
            // SwiftUI's global frame is top-left in the window; the event's is bottom-left.
            let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
            guard canvasFrame.contains(point) else { return event }
            if event.type == .magnify {
                setZoom(zoom * (1 + event.magnification))
                return nil
            }
            guard zoom > 1 else { return event }
            pan = CGSize(width: pan.width + event.scrollingDeltaX, height: pan.height + event.scrollingDeltaY)
            clampPan()
            return nil
        }
    }
}
