import PDFKit
import SwiftUI
import UIKit

// Review: tap a spot or drag a box on an image or a PDF page, and add a note to each.
// The same feedback as the Mac's Image Review (ReviewNotes words it), finished in the
// session's message box: the notes as text, and marked-up copies as pending images.

/// One image in a series (e.g. a multi-image message).
struct MobileReviewSeriesItem: Identifiable {
    let id: UUID
    let name: String
    /// Already-loaded thumbnail/display copy so switching feels instant.
    var initialImage: UIImage?
    /// Loads the full-resolution image when viewed or exported.
    var load: () async -> UIImage?
}

/// What a review opens on: an image from the chat, a series of images, or a PDF at the page being read.
enum MobileReviewSource {
    case image(UIImage, name: String)
    /// A series of images; `index` is 0-based.
    case series([MobileReviewSeriesItem], index: Int)
    /// `page` is 0-based: the page the viewer was showing.
    case pdf(PDFDocument, name: String, page: Int)
}

/// A chat picture opened to comment on: what else its bar offers.
struct MobileReviewExtras {
    let image: UIImage
    /// Draw on the currently displayed image (Mark Up), when the place it came from allows it.
    var draw: ((UIImage) -> Void)?

    init(image: UIImage, draw: (() -> Void)? = nil) {
        self.image = image
        self.draw = draw.map { action in { _ in action() } }
    }

    init(image: UIImage, drawImage: ((UIImage) -> Void)?) {
        self.image = image
        self.draw = drawImage
    }
}

struct MobileReviewRequest: Identifiable {
    let id = UUID()
    var source: MobileReviewSource
    var initialTool: ReviewToolMode = .comment
}

/// Feedback for the message box: the words, and the marked-up pictures to send with them.
struct MobileReviewResult {
    var text: String
    var images: [PendingImage]
}

/// Interaction mode in the mobile image/PDF review screen.
enum ReviewToolMode: Equatable {
    /// Default for images: one-finger swipe moves between images, pinch zooms, drag pans when zoomed.
    case browse
    /// Tap to mark a spot or drag to mark an area, with numbered note bubbles.
    case comment
    /// Freehand colored pen markup directly on the image.
    case pen
}

/// Named markup colors so each unique color used can be given its own comment.
struct ReviewPenColor: Identifiable, Hashable {
    let id: String
    let name: String
    let uiColor: UIColor

    var color: Color { Color(uiColor: uiColor) }

    static let palette: [ReviewPenColor] = [
        ReviewPenColor(id: "red", name: "Red", uiColor: UIColor(red: 0.96, green: 0.26, blue: 0.21, alpha: 1)),
        ReviewPenColor(id: "orange", name: "Orange", uiColor: UIColor(red: 1.0, green: 0.58, blue: 0.0, alpha: 1)),
        ReviewPenColor(id: "yellow", name: "Yellow", uiColor: UIColor(red: 1.0, green: 0.84, blue: 0.04, alpha: 1)),
        ReviewPenColor(id: "green", name: "Green", uiColor: UIColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)),
        ReviewPenColor(id: "blue", name: "Blue", uiColor: UIColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1)),
        ReviewPenColor(id: "purple", name: "Purple", uiColor: UIColor(red: 0.69, green: 0.32, blue: 0.87, alpha: 1)),
        ReviewPenColor(id: "pink", name: "Pink", uiColor: UIColor(red: 1.0, green: 0.22, blue: 0.60, alpha: 1)),
        ReviewPenColor(id: "white", name: "White", uiColor: .white),
        ReviewPenColor(id: "black", name: "Black", uiColor: .black),
    ]

    static func byID(_ id: String) -> ReviewPenColor? {
        palette.first { $0.id == id }
    }
}

/// One freehand pen stroke in normalized 0–1 image coordinates.
struct ReviewStroke: Identifiable, Equatable {
    let id: UUID
    /// 1-based page/image index for PDF or image series; nil for a single image.
    var page: Int?
    var colorID: String
    var points: [CGPoint]
    /// Stroke thickness as a fraction of the image's longer side.
    var widthRatio: CGFloat

    init(id: UUID = UUID(), page: Int?, colorID: String, points: [CGPoint], widthRatio: CGFloat = 0.0065) {
        self.id = id
        self.page = page
        self.colorID = colorID
        self.points = points
        self.widthRatio = widthRatio
    }

    var uiColor: UIColor { ReviewPenColor.byID(colorID)?.uiColor ?? .systemRed }
}

extension MobileComposerDraft where Image == PendingImage {
    /// Puts review feedback in the box, after anything already typed there, and asks the
    /// chat to send it (Send in the review sends, Shelby 2026-11-19).
    func add(_ review: MobileReviewResult, send: Bool = true) {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !review.text.isEmpty { text = typed.isEmpty ? review.text : typed + "\n\n" + review.text }
        images.append(contentsOf: review.images)
        if send { sendPending = true }
    }
}

/// Full screen: swipe between images by default, or toggle Comment (spot/area notes) or Pen
/// (colored freehand markup with per-color comments). PDFs and series keep each page/image's marks
/// and strokes. Send hands back the feedback; the presenter puts it in the session's message box.
struct MobileReviewView: View {
    let source: MobileReviewSource
    let extras: MobileReviewExtras?
    let submitTitle: String
    let originalAttached: Bool
    /// When true (e.g. a newly captured screenshot), Done/Add is enabled even with zero marks or
    /// strokes and attaches the unannotated image on its own.
    let alwaysAttachImage: Bool
    /// The screenshot shortcut keeps the editor mounted while asking for a thread name.
    let dismissOnAdd: Bool
    let onAdd: (MobileReviewResult) -> Void
    @State private var extrasNote: String?

    private struct Mark: Identifiable {
        let id = UUID()
        /// 1-based page of a PDF or image series; nil for a single image.
        var page: Int?
        /// 0–1 coordinates of the image or page; zero size is a spot.
        var rect: CGRect
        var comment = ""
    }
    private struct ColorCommentKey: Hashable {
        var page: Int?
        var colorID: String
    }
    private enum Edit {
        case addedMark(UUID)
        case removedMark(Mark, at: Int)
        case addedStroke(UUID)
        case removedStroke(ReviewStroke, at: Int)
    }
    private enum RedoEdit {
        case addedMark(Mark, at: Int)
        case removedMark(UUID)
        case addedStroke(ReviewStroke, at: Int)
        case removedStroke(UUID)
    }
    private enum Field: Hashable { case mark(UUID) }

    @Environment(\.dismiss) private var dismiss
    @State private var tool: ReviewToolMode
    @State private var penColorID: String = ReviewPenColor.palette[0].id
    @State private var penWidthRatio: CGFloat = 0.0065
    @State private var marks: [Mark] = []
    @State private var strokes: [ReviewStroke] = []
    @State private var colorComments: [ColorCommentKey: String] = [:]
    @State private var edits: [Edit] = []
    @State private var redoEdits: [RedoEdit] = []
    @State private var pageIndex: Int
    @State private var picture: UIImage?
    @State private var seriesCache: [Int: UIImage] = [:]
    @State private var pdfCache: [Int: UIImage] = [:]
    @State private var overall = ""
    @State private var problem: String?
    @State private var adding = false
    @State private var confirmingCancel = false
    /// The note being written, in its bubble on the picture (Shelby, 2026-11-19: a bubble
    /// where you touch, not a panel beside the picture).
    @State private var editing: UUID?
    /// Where the picture sits in the canvas, so the bubble follows zoom and pan.
    @State private var pictureFrame: CGRect = .zero
    @State private var showingReview = false
    @State private var showingColorNotes = false
    @State private var openAfterList: UUID?
    @State private var openColorNotesAfterList = false
    @State private var bubbleHeight: CGFloat = 110
    @FocusState private var focus: Field?

    init(source: MobileReviewSource, extras: MobileReviewExtras? = nil, submitTitle: String = "Send",
         originalAttached: Bool = false, alwaysAttachImage: Bool = false, initialTool: ReviewToolMode = .browse,
         dismissOnAdd: Bool = true, onAdd: @escaping (MobileReviewResult) -> Void) {
        self.source = source
        self.extras = extras
        self.submitTitle = submitTitle
        self.originalAttached = originalAttached
        self.alwaysAttachImage = alwaysAttachImage
        self.dismissOnAdd = dismissOnAdd
        self.onAdd = onAdd
        _tool = State(initialValue: initialTool)
        switch source {
        case .pdf(let document, _, let page):
            _pageIndex = State(initialValue: min(max(page, 0), max(document.pageCount - 1, 0)))
        case .series(let items, let index):
            _pageIndex = State(initialValue: min(max(index, 0), max(items.count - 1, 0)))
        case .image:
            _pageIndex = State(initialValue: 0)
        }
    }

    private var name: String {
        switch source {
        case .image(_, let name), .pdf(_, let name, _): name
        case .series(let items, _): items.indices.contains(pageIndex) ? items[pageIndex].name : "Image"
        }
    }
    private var document: PDFDocument? {
        if case .pdf(let document, _, _) = source { return document }
        return nil
    }
    private var seriesItems: [MobileReviewSeriesItem]? {
        if case .series(let items, _) = source { return items }
        return nil
    }
    private var pageCount: Int {
        if let document { return document.pageCount }
        if let seriesItems { return seriesItems.count }
        return 1
    }
    /// The page/item marks and strokes go on: 1-based for a PDF or image series, nil for a single image.
    private var page: Int? { (document != nil || seriesItems != nil) ? pageIndex + 1 : nil }
    private var pageMarks: [Mark] { marks.filter { $0.page == page } }
    private var pageStrokes: [ReviewStroke] { strokes.filter { $0.page == page } }
    private var pageUniqueColors: [ReviewPenColor] { uniqueColors(for: page) }
    private var activePenColor: ReviewPenColor { ReviewPenColor.byID(penColorID) ?? ReviewPenColor.palette[0] }
    private var hasFeedback: Bool {
        !marks.isEmpty || !strokes.isEmpty || !overall.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var totalNotesCount: Int {
        let colorNoteCount = allAnnotatedPages.reduce(0) { sum, targetPage in
            sum + uniqueColors(for: targetPage).filter { !commentText(page: targetPage, colorID: $0.id).isEmpty }.count
        }
        return marks.count + colorNoteCount
    }
    private var allAnnotatedPages: [Int?] {
        let pages = Set(marks.map(\.page) + strokes.map(\.page))
        return pages.sorted { ($0 ?? 0) < ($1 ?? 0) }
    }

    var body: some View {
        GeometryReader { space in
            // An iPhone held upright has no room up top for every button: iOS put Pen and Send away
            // in a "…" menu. Comment and Pen go in the bottom bar there; the closed Duo (466 points)
            // has its side strip for them.
            editor(toolsBelow: space.size.width + space.safeAreaInsets.leading + space.safeAreaInsets.trailing < 450)
        }
    }

    private func editor(toolsBelow: Bool) -> some View {
        NavigationStack {
            canvasArea(toolsBelow: toolsBelow)
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if hasFeedback { confirmingCancel = true } else { dismiss() } }
                        .keyboardShortcut(.cancelAction)
                }
                // Every note in one list, optional Prev/Next for image series, and Comment/Pen toggles —
                // each separated into its own Liquid Glass button in the right panel on iOS 26+.
                ToolbarItem(placement: .primaryAction) {
                    Button { closeBubble(); showingReview = true } label: {
                        Label(totalNotesCount == 0 ? "Review" : "Review (\(totalNotesCount))", systemImage: "list.bullet.rectangle")
                    }
                    .accessibilityLabel(totalNotesCount == 0 ? "Review notes" : "Review notes, \(totalNotesCount)")
                    .accessibilityIdentifier("reviewList")
                }
                if seriesItems != nil, pageCount > 1 {
                    if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
                    ToolbarItem(placement: .primaryAction) {
                        Button { turn(-1) } label: {
                            Label("Previous Image", systemImage: "chevron.left")
                        }
                        .disabled(pageIndex == 0)
                        .accessibilityLabel("Previous Image")
                        .accessibilityIdentifier("reviewPrevImage")
                    }
                    if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
                    ToolbarItem(placement: .primaryAction) {
                        Button { turn(1) } label: {
                            Label("Next Image", systemImage: "chevron.right")
                        }
                        .disabled(pageIndex >= pageCount - 1)
                        .accessibilityLabel("Next Image")
                        .accessibilityIdentifier("reviewNextImage")
                    }
                }
                if !toolsBelow {
                    if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
                    ToolbarItem(placement: .primaryAction) {
                        commentToggleButton
                    }
                    if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
                    ToolbarItem(placement: .primaryAction) {
                        penToggleButton
                    }
                } else if #available(iOS 26, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction) // or Next and Send share one pill
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitTitle) { add() }
                        .bold()
                        .accessibilityIdentifier("reviewSend")
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled((!alwaysAttachImage && !hasFeedback) || adding || picture == nil)
                }
            }
            .confirmationDialog("Discard this feedback?", isPresented: $confirmingCancel, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .sheet(isPresented: $showingReview, onDismiss: {
                // A note picked in the list opens once the list has gone.
                if let id = openAfterList {
                    openAfterList = nil
                    focusNote(id)
                } else if openColorNotesAfterList {
                    openColorNotesAfterList = false
                    showingColorNotes = true
                }
            }) { reviewList }
            .sheet(isPresented: $showingColorNotes) { markupColorNotesSheet }
            .task(id: pageIndex) { await showPage() }
            .onChange(of: focus) { _, _ in tidyNotes() }
        }
    }

    // MARK: - Picture

    private func canvasArea(toolsBelow: Bool) -> some View {
        VStack(spacing: 0) {
            ZStack {
                Color(uiColor: .systemGray6)
                ReviewCanvas(
                    image: picture,
                    previousImage: previousImage,
                    nextImage: nextImage,
                    pageKey: pageIndex,
                    canTurnPrevious: pageIndex > 0,
                    canTurnNext: pageIndex < pageCount - 1,
                    mode: tool,
                    marks: pageMarks.map(\.rect),
                    strokes: pageStrokes,
                    penColor: activePenColor.uiColor,
                    penWidthRatio: penWidthRatio,
                    highlighted: pageMarks.firstIndex { editing == $0.id },
                    label: document == nil ? "Image to mark" : "Page \(pageIndex + 1)",
                    turnsPages: pageCount > 1,
                    onMark: addMark,
                    onStroke: addStroke,
                    onSelect: { index in
                        let current = pageMarks
                        guard current.indices.contains(index) else { return }
                        focusNote(current[index].id)
                    },
                    onBeginSwipe: closeBubble,
                    onTurn: { offset in
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        turn(offset)
                    },
                    onFrame: { pictureFrame = $0 })
                if picture == nil { ProgressView() }
                GeometryReader { space in bubble(in: space.size) }
                if !pageUniqueColors.isEmpty, picture != nil {
                    VStack {
                        HStack {
                            Spacer()
                            markupCornerPin
                        }
                        Spacer()
                    }
                    .padding(12)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                }
            }
            .clipped()
            if tool == .pen {
                penPaletteBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            canvasBar(toolsBelow: toolsBelow)
        }
        .animation(.easeInOut(duration: 0.18), value: tool)
        .animation(.easeInOut(duration: 0.18), value: pageUniqueColors.count)
    }

    /// Corner pin shown whenever this image/page has pen markup; opens per-color comments.
    private var markupCornerPin: some View {
        let colors = pageUniqueColors
        let filledCount = colors.filter { !commentText(page: page, colorID: $0.id).isEmpty }.count
        return Button {
            closeBubble()
            showingColorNotes = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: filledCount > 0 ? "pin.fill" : "pin")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(filledCount > 0 ? Color.orange : Color.primary)
                HStack(spacing: -4) {
                    ForEach(colors) { swatch in
                        Circle()
                            .fill(swatch.color)
                            .frame(width: 12, height: 12)
                            .overlay(Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 1.5))
                    }
                }
                Text(filledCount > 0 ? "\(filledCount)/\(colors.count)" : "Notes")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(Capsule().fill(.regularMaterial))
            .overlay(Capsule().strokeBorder(filledCount > 0 ? Color.orange.opacity(0.8) : Color.primary.opacity(0.18), lineWidth: 1.25))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reviewMarkupPin")
        .accessibilityLabel("Markup color notes")
        .accessibilityValue("\(filledCount) of \(colors.count) colors commented")
    }

    /// Color & stroke width picker shown while Pen mode is active.
    private var penPaletteBar: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(ReviewPenColor.palette) { swatch in
                        let selected = swatch.id == penColorID
                        Button {
                            penColorID = swatch.id
                        } label: {
                            Circle()
                                .fill(swatch.color)
                                .frame(width: 24, height: 24)
                                .overlay(
                                    Circle().strokeBorder(
                                        swatch.id == "white" ? Color.gray.opacity(0.55) : Color.white.opacity(swatch.id == "black" ? 0.45 : 0.15),
                                        lineWidth: 1
                                    )
                                )
                                .padding(3)
                                .overlay(
                                    Circle().strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 2.2)
                                )
                                .frame(width: 34, height: 34)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(swatch.name)
                        .accessibilityIdentifier("reviewPenColor-\(swatch.id)")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 4)
            }
            Divider().frame(height: 22)
            HStack(spacing: 6) {
                ForEach([(CGFloat(0.004), CGFloat(6), "Thin"), (CGFloat(0.0065), CGFloat(9), "Medium"), (CGFloat(0.011), CGFloat(13), "Thick")], id: \.2) { ratio, dotSize, label in
                    let selected = abs(penWidthRatio - ratio) < 0.0005
                    Button {
                        penWidthRatio = ratio
                    } label: {
                        Circle()
                            .fill(selected ? activePenColor.color : Color.secondary.opacity(0.6))
                            .frame(width: dotSize, height: dotSize)
                            .overlay(
                                Circle().strokeBorder(activePenColor.id == "white" && selected ? Color.gray.opacity(0.6) : .clear, lineWidth: 1)
                            )
                            .frame(width: 28, height: 34)
                            .background(selected ? Circle().fill(Color.primary.opacity(0.12)) : nil)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(label) pen")
                    .accessibilityIdentifier("reviewPenWidth-\(label.lowercased())")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    /// Undo & Redo, page/series indicator, Comment & Pen where the top has no room, and
    /// share/save actions.
    private func canvasBar(toolsBelow: Bool) -> some View {
        let currentImage = picture ?? extras?.image
        return HStack(spacing: 2) {
            Button(action: undo) {
                Label("Undo", systemImage: "arrow.uturn.backward")
                    .labelStyle(.iconOnly)
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(edits.isEmpty)
            .accessibilityLabel("Undo")
            .accessibilityIdentifier("reviewUndo")
            Button(action: redo) {
                Label("Redo", systemImage: "arrow.uturn.forward")
                    .labelStyle(.iconOnly)
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(redoEdits.isEmpty)
            .accessibilityLabel("Redo")
            .accessibilityIdentifier("reviewRedo")
            Spacer(minLength: 4)
            if document != nil {
                Button { turn(-1) } label: {
                    Image(systemName: "chevron.left").frame(width: 34, height: 44).contentShape(Rectangle())
                }
                .disabled(pageIndex == 0)
                .accessibilityLabel("Previous Page")
                Text("Page \(pageIndex + 1) of \(pageCount)")
                    .font(.subheadline.monospacedDigit())
                    .accessibilityIdentifier("reviewPageLabel")
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Button { turn(1) } label: {
                    Image(systemName: "chevron.right").frame(width: 34, height: 44).contentShape(Rectangle())
                }
                .disabled(pageIndex >= pageCount - 1)
                .accessibilityLabel("Next Page")
            } else if seriesItems != nil, pageCount > 1 {
                Text("\(pageIndex + 1) of \(pageCount)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityIdentifier("reviewSeriesLabel")
            }
            Spacer(minLength: 4)
            if toolsBelow {
                commentToggleButton.frame(width: 34, height: 44)
                penToggleButton.frame(width: 34, height: 44)
            }
            if extras != nil, let activeImage = currentImage {
                barButton("square.and.arrow.down", "Save to Photos") { MobilePhotos.save(activeImage) { extrasNote = $0 } }
                ShareLink(item: Image(uiImage: activeImage), preview: SharePreview(name, image: Image(uiImage: activeImage))) {
                    Image(systemName: "square.and.arrow.up").frame(width: 34, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Share")
                barButton("doc.on.doc", "Copy") { UIPasteboard.general.image = activeImage; extrasNote = "Copied." }
            }
        }
        .font(.body.weight(.semibold))
        .padding(.horizontal, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .alert(extrasNote ?? "", isPresented: Binding(get: { extrasNote != nil }, set: { if !$0 { extrasNote = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    private var commentToggleButton: some View {
        Button {
            if tool == .comment {
                closeBubble()
                tool = .browse
            } else {
                tool = .comment
            }
        } label: {
            Image(systemName: tool == .comment ? "text.bubble.fill" : "text.bubble")
                .foregroundStyle(tool == .comment ? Color.white : Color.primary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(tool == .comment ? Color.orange : Color.clear))
        }
        .tint(tool == .comment ? .orange : nil)
        .accessibilityLabel("Comment")
        .accessibilityIdentifier("reviewCommentToggle")
        .accessibilityAddTraits(tool == .comment ? .isSelected : [])
        .accessibilityValue(tool == .comment ? "On" : "Off")
    }

    private var penToggleButton: some View {
        Button {
            if tool == .pen {
                tool = .browse
            } else {
                closeBubble()
                tool = .pen
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "pencil.tip")
                    .foregroundStyle(tool == .pen ? penToggleForeground : Color.primary)
                if tool != .pen, !pageUniqueColors.isEmpty {
                    Circle()
                        .fill(activePenColor.color)
                        .frame(width: 7, height: 7)
                        .offset(x: 3, y: 2)
                }
            }
            .frame(width: 30, height: 30)
            .background(Circle().fill(tool == .pen ? activePenColor.color : Color.clear))
            .overlay(
                Circle().strokeBorder(tool == .pen && activePenColor.id == "white" ? Color.gray.opacity(0.55) : .clear, lineWidth: 1)
            )
        }
        .tint(tool == .pen ? activePenColor.color : nil)
        .accessibilityLabel("Pen")
        .accessibilityIdentifier("reviewPenToggle")
        .accessibilityAddTraits(tool == .pen ? .isSelected : [])
        .accessibilityValue(tool == .pen ? "On, \(activePenColor.name)" : "Off")
    }

    private var penToggleForeground: Color {
        switch activePenColor.id {
        case "white", "yellow": return .black
        default: return .white
        }
    }

    private func barButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 34, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    private func cachedImage(at index: Int) -> UIImage? {
        guard index >= 0, index < pageCount else { return nil }
        switch source {
        case .image(let image, _):
            return index == 0 ? image : nil
        case .series(let items, _):
            guard items.indices.contains(index) else { return nil }
            return seriesCache[index] ?? items[index].initialImage
        case .pdf:
            return pdfCache[index]
        }
    }

    private var previousImage: UIImage? { cachedImage(at: pageIndex - 1) }
    private var nextImage: UIImage? { cachedImage(at: pageIndex + 1) }

    private func showPage() async {
        switch source {
        case .image(let image, _):
            picture = image
        case .series(let items, _):
            guard items.indices.contains(pageIndex) else { return }
            let targetIndex = pageIndex
            let item = items[targetIndex]
            picture = seriesCache[targetIndex] ?? item.initialImage
            if seriesCache[targetIndex] == nil, let loaded = await item.load(), !Task.isCancelled, pageIndex == targetIndex {
                seriesCache[targetIndex] = loaded
                picture = loaded
            }
            seriesCache = seriesCache.filter { abs($0.key - targetIndex) <= 1 }
            for neighbor in [targetIndex + 1, targetIndex - 1] where items.indices.contains(neighbor) {
                guard !Task.isCancelled, pageIndex == targetIndex else { return }
                if seriesCache[neighbor] == nil, let loaded = await items[neighbor].load(), !Task.isCancelled {
                    seriesCache[neighbor] = loaded
                }
            }
        case .pdf(let document, _, _):
            let targetIndex = pageIndex
            if let cached = pdfCache[targetIndex] {
                picture = cached
            } else {
                picture = nil
                guard !Task.isCancelled, pageIndex == targetIndex, let pdfPage = document.page(at: targetIndex) else { return }
                nonisolated(unsafe) let pageRef = pdfPage
                let rendered = await Task.detached(priority: .userInitiated) {
                    ReviewRendering.page(pageRef, longSide: 2200)
                }.value
                guard !Task.isCancelled, pageIndex == targetIndex else { return }
                pdfCache[targetIndex] = rendered
                picture = rendered
            }
            pdfCache = pdfCache.filter { abs($0.key - targetIndex) <= 1 }
            for neighbor in [targetIndex + 1, targetIndex - 1] where neighbor >= 0 && neighbor < document.pageCount {
                guard !Task.isCancelled, pageIndex == targetIndex else { return }
                if pdfCache[neighbor] == nil, let pdfPage = document.page(at: neighbor) {
                    nonisolated(unsafe) let pageRef = pdfPage
                    let rendered = await Task.detached(priority: .utility) {
                        ReviewRendering.page(pageRef, longSide: 2200)
                    }.value
                    guard !Task.isCancelled, pageIndex == targetIndex else { return }
                    pdfCache[neighbor] = rendered
                }
            }
        }
    }

    private func turn(_ offset: Int) {
        let target = pageIndex + offset
        guard pageCount > 1, target >= 0, target < pageCount else { return }
        closeBubble()
        pageIndex = target
    }

    // MARK: - Marks & Strokes

    private func addMark(_ rect: CGRect) {
        let mark = Mark(page: page, rect: ReviewNotes.isPoint(rect) ? CGRect(origin: rect.origin, size: .zero) : rect)
        marks.append(mark)
        edits.append(.addedMark(mark.id))
        redoEdits.removeAll()
        problem = nil
        focusNote(mark.id)
    }

    private func addStroke(_ points: [CGPoint]) {
        guard !points.isEmpty else { return }
        let stroke = ReviewStroke(page: page, colorID: penColorID, points: points, widthRatio: penWidthRatio)
        strokes.append(stroke)
        edits.append(.addedStroke(stroke.id))
        redoEdits.removeAll()
        problem = nil
    }

    private func uniqueColors(for targetPage: Int?) -> [ReviewPenColor] {
        var seen: Set<String> = []
        var ordered: [ReviewPenColor] = []
        for stroke in strokes where stroke.page == targetPage {
            if seen.insert(stroke.colorID).inserted, let color = ReviewPenColor.byID(stroke.colorID) {
                ordered.append(color)
            }
        }
        return ordered
    }

    private func strokeCount(page targetPage: Int?, colorID: String) -> Int {
        strokes.filter { $0.page == targetPage && $0.colorID == colorID }.count
    }

    private func commentText(page targetPage: Int?, colorID: String) -> String {
        Self.oneLine(colorComments[ColorCommentKey(page: targetPage, colorID: colorID)] ?? "")
    }

    private func colorCommentBinding(page targetPage: Int?, colorID: String) -> Binding<String> {
        let key = ColorCommentKey(page: targetPage, colorID: colorID)
        return Binding {
            colorComments[key] ?? ""
        } set: { value in
            colorComments[key] = value
        }
    }

    /// Opens the note's bubble on the picture, with the keyboard (once the field is there).
    private func focusNote(_ id: UUID) {
        editing = id
        DispatchQueue.main.async { if editing == id { focus = .mark(id) } }
    }

    private func closeBubble() {
        editing = nil
        focus = nil
    }

    private func remove(_ mark: Mark) {
        guard let index = marks.firstIndex(where: { $0.id == mark.id }) else { return }
        if editing == mark.id { closeBubble() }
        edits.append(.removedMark(marks[index], at: index))
        redoEdits.removeAll()
        marks.remove(at: index)
    }

    /// Takes back the last mark or pen stroke added or removed, on whichever image/page it was.
    private func undo() {
        guard let edit = edits.popLast() else { return }
        switch edit {
        case .addedMark(let id):
            guard let index = marks.firstIndex(where: { $0.id == id }) else { return }
            let removed = marks[index]
            show(removed.page)
            if editing == id { closeBubble() }
            marks.remove(at: index)
            redoEdits.append(.addedMark(removed, at: index))
        case .removedMark(let mark, let index):
            show(mark.page)
            marks.insert(mark, at: min(index, marks.count))
            redoEdits.append(.removedMark(mark.id))
        case .addedStroke(let id):
            guard let index = strokes.firstIndex(where: { $0.id == id }) else { return }
            let removed = strokes[index]
            show(removed.page)
            strokes.remove(at: index)
            redoEdits.append(.addedStroke(removed, at: index))
        case .removedStroke(let stroke, let index):
            show(stroke.page)
            strokes.insert(stroke, at: min(index, strokes.count))
            redoEdits.append(.removedStroke(stroke.id))
        }
    }

    /// Re-applies the last undone mark or pen stroke addition or removal.
    private func redo() {
        guard let edit = redoEdits.popLast() else { return }
        switch edit {
        case .addedMark(let mark, let index):
            show(mark.page)
            marks.insert(mark, at: min(index, marks.count))
            edits.append(.addedMark(mark.id))
        case .removedMark(let id):
            guard let index = marks.firstIndex(where: { $0.id == id }) else { return }
            let removed = marks[index]
            show(removed.page)
            if editing == id { closeBubble() }
            marks.remove(at: index)
            edits.append(.removedMark(removed, at: index))
        case .addedStroke(let stroke, let index):
            show(stroke.page)
            strokes.insert(stroke, at: min(index, strokes.count))
            edits.append(.addedStroke(stroke.id))
        case .removedStroke(let id):
            guard let index = strokes.firstIndex(where: { $0.id == id }) else { return }
            let removed = strokes[index]
            show(removed.page)
            strokes.remove(at: index)
            edits.append(.removedStroke(removed, at: index))
        }
    }

    private func show(_ page: Int?) {
        if let page, page - 1 != pageIndex { closeBubble(); pageIndex = page - 1 }
    }

    private func comment(_ id: UUID) -> Binding<String> {
        Binding {
            marks.first { $0.id == id }?.comment ?? ""
        } set: { value in
            guard let index = marks.firstIndex(where: { $0.id == id }) else { return }
            marks[index].comment = value
            // Return finishes the note and closes its bubble (tidyNotes takes the break out).
            if value.contains("\n") { closeBubble() }
        }
    }

    /// One line per note, once it's no longer being typed. Changing the stored text (rather
    /// than refusing the line break) is what makes the field show the tidied note.
    private func tidyNotes() {
        for index in marks.indices where focus != .mark(marks[index].id) {
            let tidy = Self.oneLine(marks[index].comment)
            if tidy != marks[index].comment { marks[index].comment = tidy }
        }
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Notes

    /// Per-color markup comment editor opened by the corner pin.
    private var markupColorNotesSheet: some View {
        let colors = pageUniqueColors
        return NavigationStack {
            ScrollViewReader { scroll in
            List {
                Section {
                    ForEach(colors) { swatch in
                        let count = strokeCount(page: page, colorID: swatch.id)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(swatch.color)
                                    .frame(width: 18, height: 18)
                                    .overlay(
                                        Circle().strokeBorder(
                                            swatch.id == "white" ? Color.gray.opacity(0.6) : Color.primary.opacity(0.2),
                                            lineWidth: 1
                                        )
                                    )
                                Text(swatch.name)
                                    .font(.headline)
                                Spacer()
                                Text("\(count) \(count == 1 ? "stroke" : "strokes")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            TextField("What does \(swatch.name.lowercased()) mean?",
                                      text: colorCommentBinding(page: page, colorID: swatch.id),
                                      axis: .vertical)
                                .lineLimit(1...4)
                                .accessibilityLabel("\(swatch.name) markup comment")
                                .accessibilityIdentifier("reviewColorNote-\(swatch.id)")
                                .modifier(AboveKeyboard(id: swatch.id, scroll: scroll))
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    if pageCount > 1 {
                        Text(document == nil ? name : "Page \(pageIndex + 1)")
                    }
                } footer: {
                    Text("Each color's note is sent along with your marked-up image so there's clear context for every color you drew with.")
                }
            }
            }
            .navigationTitle("Markup Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingColorNotes = false }
                        .bold()
                        .accessibilityIdentifier("reviewMarkupNotesDone")
                }
            }
            .keepsBarWhileTyping()
        }
        .presentationDetents([.medium, .large])
    }

    /// The note being written, in a bubble by its mark: below it when there's room, above
    /// when not, kept inside the picture's space. Return or Done closes it.
    @ViewBuilder private func bubble(in space: CGSize) -> some View {
        let current = pageMarks
        if let id = editing, let index = current.firstIndex(where: { $0.id == id }), pictureFrame.width > 0 {
            let mark = current[index]
            let frame = pictureFrame
            let anchor = CGPoint(x: frame.minX + mark.rect.minX * frame.width,
                                 y: frame.minY + (ReviewNotes.isPoint(mark.rect) ? mark.rect.minY : mark.rect.maxY) * frame.height)
            let width = min(320, space.width - 24)
            let gap: CGFloat = 22
            let below = anchor.y + gap + bubbleHeight <= space.height - 8 || anchor.y < space.height / 2
            let y = below ? anchor.y + gap : anchor.y - gap - bubbleHeight
            let x = min(max(anchor.x - width / 2, 12), space.width - width - 12)
            noteBubble(index + 1, mark)
                .frame(width: width)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bubbleHeight = $0 }
                .offset(x: x, y: min(max(y, 8), max(8, space.height - bubbleHeight - 8)))
                .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
                .id(id)
        }
    }

    private func noteBubble(_ number: Int, _ mark: Mark) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Text("\(number)")
                    .font(.footnote.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.orange))
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                TextField("What should change here?", text: comment(mark.id), axis: .vertical)
                    .lineLimit(1...4)
                    .submitLabel(.done)
                    .focused($focus, equals: .mark(mark.id))
                    .accessibilityLabel("Note for mark \(number)")
                    .accessibilityIdentifier("reviewNote-\(number)")
                    .padding(.vertical, 4)
            }
            HStack(spacing: 12) {
                Text(ReviewNotes.isPoint(mark.rect) ? "Spot" : "Area")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(role: .destructive) { remove(mark) } label: {
                    Image(systemName: "trash").font(.subheadline)
                }
                .accessibilityLabel("Remove mark \(number)")
                Button("Done") { closeBubble() }
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("reviewNoteDone")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(uiColor: .secondarySystemBackground)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.orange.opacity(0.7), lineWidth: 1.5))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
    }

    /// Review: every note and per-color markup note, page by page, and the overall note.
    private var reviewList: some View {
        let pages = allAnnotatedPages
        return NavigationStack {
            ScrollViewReader { scroll in
            List {
                if marks.isEmpty && strokes.isEmpty {
                    Text(document == nil ? "No notes or markup yet. Turn on Comment or Pen to mark up this image."
                                         : "No notes or markup yet. Turn on Comment or Pen to mark up a page.")
                        .foregroundStyle(.secondary)
                }
                ForEach(pages, id: \.self) { targetPage in
                    let onPageMarks = marks.filter { $0.page == targetPage }
                    let onPageColors = uniqueColors(for: targetPage)
                    Section {
                        ForEach(Array(onPageMarks.enumerated()), id: \.element.id) { number, mark in
                            Button { openFromList(mark) } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Text("\(number + 1)")
                                        .font(.footnote.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .frame(width: 24, height: 24)
                                        .background(Circle().fill(Color.orange))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(mark.comment.isEmpty ? "No note yet" : Self.oneLine(mark.comment))
                                            .foregroundStyle(mark.comment.isEmpty ? .secondary : .primary)
                                        Text(ReviewNotes.isPoint(mark.rect) ? "Spot" : "Area")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                // The whole row, not just its words, opens the note.
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("reviewListNote-\(targetPage ?? 0)-\(number + 1)")
                            .swipeActions { Button("Delete", role: .destructive) { remove(mark) } }
                        }
                        ForEach(onPageColors) { swatch in
                            let note = commentText(page: targetPage, colorID: swatch.id)
                            Button { openColorNotesFromList(page: targetPage) } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Circle()
                                        .fill(swatch.color)
                                        .frame(width: 22, height: 22)
                                        .overlay(
                                            Circle().strokeBorder(
                                                swatch.id == "white" ? Color.gray.opacity(0.6) : Color.primary.opacity(0.2),
                                                lineWidth: 1
                                            )
                                        )
                                        .padding(.top, 1)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(note.isEmpty ? "\(swatch.name) markup (add note)" : note)
                                            .foregroundStyle(note.isEmpty ? .secondary : .primary)
                                        Text("\(swatch.name) pen")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("reviewListColor-\(targetPage ?? 0)-\(swatch.id)")
                        }
                    } header: {
                        if let targetPage {
                            if let seriesItems, seriesItems.indices.contains(targetPage - 1) {
                                Text(seriesItems[targetPage - 1].name)
                            } else {
                                Text("Page \(targetPage)")
                            }
                        }
                    }
                }
                Section("Overall note") {
                    TextField("Optional", text: $overall, axis: .vertical)
                        .lineLimit(1...5)
                        .accessibilityLabel("Overall note")
                        .accessibilityIdentifier("reviewOverallNote")
                        .modifier(AboveKeyboard(id: "overall", scroll: scroll))
                    if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
                }
            }
            }
            .navigationTitle(totalNotesCount == 0 ? "Notes" : "Notes (\(totalNotesCount))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingReview = false }.accessibilityIdentifier("reviewListDone")
                }
            }
            .keepsBarWhileTyping()
        }
        .presentationDetents([.medium, .large])
    }

    /// From the list: back to that note's page, with its bubble open.
    private func openFromList(_ mark: Mark) {
        show(mark.page)
        openAfterList = mark.id
        showingReview = false
    }

    private func openColorNotesFromList(page targetPage: Int?) {
        show(targetPage)
        openColorNotesAfterList = true
        showingReview = false
    }

    // MARK: - Adding to the message

    private func markupColorLines(for targetPage: Int?) -> [String] {
        let colors = uniqueColors(for: targetPage)
        let commented = colors.compactMap { swatch -> String? in
            let note = commentText(page: targetPage, colorID: swatch.id)
            return note.isEmpty ? nil : "- \(swatch.name): \(note)"
        }
        guard !commented.isEmpty else { return [] }
        var lines: [String] = []
        for swatch in colors {
            let note = commentText(page: targetPage, colorID: swatch.id)
            lines.append("- \(swatch.name): \(note.isEmpty ? "(no note)" : note)")
        }
        return lines
    }

    private func appendMarkupNotes(_ baseText: String, colorLines: [String], overallText: String) -> String {
        var parts: [String] = []
        let trimmedBase = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty { parts.append(trimmedBase) }
        if !colorLines.isEmpty {
            parts.append((["Markup notes:"] + colorLines).joined(separator: "\n"))
        }
        let trimmedOverall = overallText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedOverall.isEmpty {
            parts.append(parts.isEmpty ? trimmedOverall : "Overall: \(trimmedOverall)")
        }
        return parts.joined(separator: "\n\n")
    }

    private func add() {
        focus = nil
        adding = true
        let notes = marks.map { ReviewNotes.Mark(page: $0.page, rect: $0.rect, comment: Self.oneLine($0.comment)) }
        let base = (name as NSString).deletingPathExtension
        let marksSnapshot = marks
        let strokesSnapshot = strokes
        let overallSnapshot = overall
        switch source {
        case .image(let image, let name):
            let baseMessage = ReviewNotes.message(file: name, marks: notes, overall: "", originalAttached: originalAttached, drawn: !strokesSnapshot.isEmpty)
            let text = appendMarkupNotes(baseMessage, colorLines: markupColorLines(for: nil), overallText: overallSnapshot)
            let attachUnmarked = alwaysAttachImage
            let rects = marksSnapshot.map(\.rect)
            let hasMarkup = !marksSnapshot.isEmpty || !strokesSnapshot.isEmpty
            Task { @MainActor in
                var images: [PendingImage] = []
                if hasMarkup {
                    let pending = await Task.detached(priority: .userInitiated) {
                        let marked = ReviewRendering.annotated(image, marks: rects, strokes: strokesSnapshot)
                        return ReviewRendering.pending(marked, name: "Marked up \(base)")
                    }.value
                    guard let pending else { failed(); return }
                    images.append(pending)
                } else if attachUnmarked {
                    let pending = await Task.detached(priority: .userInitiated) {
                        ReviewRendering.pending(image, name: base)
                    }.value
                    guard let pending else { failed(); return }
                    images.append(pending)
                }
                finish(MobileReviewResult(text: text, images: images))
            }
        case .series(let items, _):
            let pages = Set(marksSnapshot.compactMap(\.page) + strokesSnapshot.compactMap(\.page)).sorted()
            if pages.isEmpty {
                let text = ReviewNotes.message(file: name, marks: [], overall: overallSnapshot, originalAttached: originalAttached)
                finish(MobileReviewResult(text: text, images: []))
            } else {
                Task { @MainActor in
                    var sections: [String] = []
                    var builtImages: [PendingImage] = []
                    for number in pages {
                        let idx = number - 1
                        guard items.indices.contains(idx) else { continue }
                        let item = items[idx]
                        let loaded: UIImage?
                        if let cached = seriesCache[idx] {
                            loaded = cached
                        } else if let fetched = await item.load() {
                            loaded = fetched
                        } else {
                            loaded = item.initialImage
                        }
                        guard let sourceImage = loaded else { failed(); return }
                        let itemMarks = marksSnapshot.filter { $0.page == number }
                        let itemStrokes = strokesSnapshot.filter { $0.page == number }
                        let itemRects = itemMarks.map(\.rect)
                        let itemBase = (item.name as NSString).deletingPathExtension
                        let pending = await Task.detached(priority: .userInitiated) {
                            let marked = ReviewRendering.annotated(sourceImage, marks: itemRects, strokes: itemStrokes)
                            return ReviewRendering.pending(marked, name: "Marked up \(itemBase)")
                        }.value
                        guard let pending else { failed(); return }
                        builtImages.append(pending)
                        let reviewMarks = itemMarks.map { ReviewNotes.Mark(page: nil, rect: $0.rect, comment: Self.oneLine($0.comment)) }
                        let itemMessage = ReviewNotes.message(file: item.name, marks: reviewMarks, overall: "",
                                                              originalAttached: originalAttached, drawn: !itemStrokes.isEmpty)
                        sections.append(appendMarkupNotes(itemMessage, colorLines: markupColorLines(for: number), overallText: ""))
                    }
                    let trimmedOverall = overallSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
                    var combined = sections.joined(separator: "\n\n")
                    if !trimmedOverall.isEmpty {
                        combined = combined.isEmpty ? trimmedOverall : combined + "\n\nOverall: " + trimmedOverall
                    }
                    finish(MobileReviewResult(text: combined, images: builtImages))
                }
            }
        case .pdf(let document, let name, _):
            let pages = Set(marksSnapshot.compactMap(\.page) + strokesSnapshot.compactMap(\.page)).sorted()
            let baseMessage = ReviewNotes.message(file: name, marks: notes, overall: "", attachedPages: pages, drawn: !strokesSnapshot.isEmpty)
            var extraColorBlocks: [String] = []
            for number in pages {
                let lines = markupColorLines(for: number)
                if !lines.isEmpty {
                    extraColorBlocks.append((["Page \(number) markup notes:"] + lines).joined(separator: "\n"))
                }
            }
            var parts: [String] = []
            if !baseMessage.isEmpty { parts.append(baseMessage) }
            if !extraColorBlocks.isEmpty { parts.append(extraColorBlocks.joined(separator: "\n\n")) }
            let trimmedOverall = overallSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedOverall.isEmpty { parts.append(parts.isEmpty ? trimmedOverall : "Overall: \(trimmedOverall)") }
            let finalText = parts.joined(separator: "\n\n")
            nonisolated(unsafe) let docRef = document
            Task { @MainActor in
                let builtImages: [PendingImage]? = await Task.detached(priority: .userInitiated) {
                    var out: [PendingImage] = []
                    for number in pages {
                        guard let pdfPage = docRef.page(at: number - 1) else { continue }
                        let shot = ReviewRendering.page(pdfPage, longSide: 1800)
                        let pageMarksList = marksSnapshot.filter { $0.page == number }.map(\.rect)
                        let pageStrokesList = strokesSnapshot.filter { $0.page == number }
                        let marked = ReviewRendering.annotated(shot, marks: pageMarksList, strokes: pageStrokesList)
                        guard let pending = ReviewRendering.pending(marked, name: "Marked up \(base) page \(number)") else { return nil }
                        out.append(pending)
                    }
                    return out
                }.value
                guard let builtImages else { failed(); return }
                finish(MobileReviewResult(text: finalText, images: builtImages))
            }
        }
    }

    private func finish(_ result: MobileReviewResult) {
        onAdd(result)
        if dismissOnAdd { dismiss() } else { adding = false }
    }

    private func failed() {
        adding = false
        problem = "Couldn't draw the marks on a copy. Try again."
    }
}

// MARK: - Canvas

/// The picture in UIKit, for touch handling SwiftUI doesn't give:
/// - `.browse`: one-finger swipe switches images/pages when zoomed out, one-finger pan when zoomed in,
///   pinch zooms, and tapping existing badges opens their note.
/// - `.comment`: one-finger tap marks a spot, drag marks an area; two fingers zoom, move, and turn pages.
/// - `.pen`: one-finger drag draws freehand colored strokes; two fingers zoom, move, and turn pages.
private struct ReviewCanvas: UIViewRepresentable {
    let image: UIImage?
    let previousImage: UIImage?
    let nextImage: UIImage?
    let pageKey: Int
    let canTurnPrevious: Bool
    let canTurnNext: Bool
    let mode: ReviewToolMode
    let marks: [CGRect]
    let strokes: [ReviewStroke]
    let penColor: UIColor
    let penWidthRatio: CGFloat
    let highlighted: Int?
    let label: String
    let turnsPages: Bool
    let onMark: (CGRect) -> Void
    let onStroke: ([CGPoint]) -> Void
    let onSelect: (Int) -> Void
    var onBeginSwipe: () -> Void = {}
    let onTurn: (Int) -> Void
    /// Where the picture sits in the canvas (zoomed and panned), for the note bubble.
    var onFrame: (CGRect) -> Void = { _ in }

    func makeUIView(context: Context) -> ReviewCanvasView { ReviewCanvasView() }

    func updateUIView(_ view: ReviewCanvasView, context: Context) {
        view.onFrame = onFrame
        view.onMark = onMark
        view.onStroke = onStroke
        view.onSelect = onSelect
        view.onBeginSwipe = onBeginSwipe
        view.onTurn = onTurn
        view.turnsPages = turnsPages
        view.canTurnPrevious = canTurnPrevious
        view.canTurnNext = canTurnNext
        view.previousImage = previousImage
        view.nextImage = nextImage
        view.mode = mode
        view.penColor = penColor
        view.penWidthRatio = penWidthRatio
        view.pictureLabel = label
        view.show(image, pageKey: pageKey)
        view.marks = marks
        view.strokes = strokes
        view.highlighted = highlighted
    }
}

/// Fitted offscreen neighbor slide shown peeking in while interactively swiping between images.
private final class SlidePreviewView: UIView {
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var fittedSize: CGSize = .zero

    var image: UIImage? {
        didSet {
            guard image !== oldValue else { return }
            imageView.image = image
            imageView.layer.magnificationFilter = (image?.prefersNearestNeighborScaling == true) ? .nearest : .linear
            imageView.layer.minificationFilter = .trilinear
            if image != nil {
                spinner.stopAnimating()
            } else if !isHidden {
                spinner.startAnimating()
            }
            layoutImage()
        }
    }

    override var isHidden: Bool {
        didSet {
            if isHidden {
                spinner.stopAnimating()
            } else if image == nil {
                spinner.startAnimating()
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
        imageView.layer.shadowColor = UIColor.black.cgColor
        imageView.layer.shadowOpacity = 0.18
        imageView.layer.shadowRadius = 6
        imageView.layer.shadowOffset = CGSize(width: 0, height: 2)
        addSubview(imageView)
        spinner.hidesWhenStopped = true
        addSubview(spinner)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        if bounds.size != fittedSize { layoutImage() }
    }

    private func layoutImage() {
        fittedSize = bounds.size
        guard let image, image.size.width > 0, image.size.height > 0, bounds.width > 24, bounds.height > 24 else {
            imageView.frame = .zero
            imageView.layer.shadowPath = nil
            return
        }
        let room = bounds.insetBy(dx: 12, dy: 12).size
        let scale = min(room.width / image.size.width, room.height / image.size.height)
        let size = CGSize(width: floor(image.size.width * scale), height: floor(image.size.height * scale))
        let origin = CGPoint(x: floor((bounds.width - size.width) / 2), y: floor((bounds.height - size.height) / 2))
        imageView.frame = CGRect(origin: origin, size: size)
        imageView.layer.shadowPath = UIBezierPath(rect: CGRect(origin: .zero, size: size)).cgPath
    }
}

final class ReviewCanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onMark: (CGRect) -> Void = { _ in }
    var onStroke: ([CGPoint]) -> Void = { _ in }
    var onSelect: (Int) -> Void = { _ in }
    var onBeginSwipe: () -> Void = {}
    var onTurn: (Int) -> Void = { _ in }
    var onFrame: (CGRect) -> Void = { _ in }
    private var reportedFrame: CGRect?
    var marks: [CGRect] = [] { didSet { if marks != oldValue { overlay.setNeedsDisplay() } } }
    var strokes: [ReviewStroke] = [] { didSet { if strokes != oldValue { overlay.setNeedsDisplay() } } }
    var penColor: UIColor = .systemRed
    var penWidthRatio: CGFloat = 0.0065
    var highlighted: Int? { didSet { if highlighted != oldValue { overlay.setNeedsDisplay() } } }
    var mode: ReviewToolMode = .browse { didSet { if mode != oldValue { updateGestureMode() } } }
    var turnsPages = false { didSet { if turnsPages != oldValue { updateGestureMode() } } }
    var canTurnPrevious = false
    var canTurnNext = false
    var previousImage: UIImage? { didSet { if !isAnimatingTurn { previousSlide.image = previousImage } } }
    var nextImage: UIImage? { didSet { if !isAnimatingTurn { nextSlide.image = nextImage } } }
    var pictureLabel = "" { didSet { imageView.accessibilityLabel = pictureLabel } }

    private let pageGap: CGFloat = 20
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let overlay = ReviewMarksOverlay()
    private let previousSlide = SlidePreviewView()
    private let nextSlide = SlidePreviewView()
    private var image: UIImage?
    private var currentPageKey: Int?
    private var pendingCommittedPageKey: Int?
    private var isSwiping = false
    private var isAnimatingTurn = false
    private var fittedFor: CGSize = .zero
    private var drag: UIPanGestureRecognizer!
    private var penDrag: UIPanGestureRecognizer!
    private var browseSwipePan: UIPanGestureRecognizer!
    private var twoFingerSwipes: [UISwipeGestureRecognizer] = []
    private var dragStart: CGPoint?
    /// The area being dragged out, in 0–1 coordinates.
    fileprivate var dragRect: CGRect?
    /// The pen stroke currently being drawn, in 0–1 coordinates.
    fileprivate var activeStrokePoints: [CGPoint] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.panGestureRecognizer.minimumNumberOfTouches = 1
        scrollView.backgroundColor = .clear
        imageView.layer.shadowColor = UIColor.black.cgColor
        imageView.layer.shadowOpacity = 0.18
        imageView.layer.shadowRadius = 6
        imageView.layer.shadowOffset = CGSize(width: 0, height: 2)
        imageView.isAccessibilityElement = true
        imageView.accessibilityIdentifier = "reviewPicture"
        imageView.accessibilityTraits = [.image, .allowsDirectInteraction]
        scrollView.addSubview(imageView)

        previousSlide.isHidden = true
        nextSlide.isHidden = true
        addSubview(previousSlide)
        addSubview(nextSlide)
        addSubview(scrollView)
        overlay.canvas = self
        overlay.isUserInteractionEnabled = false
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.contentMode = .redraw
        addSubview(overlay)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        scrollView.addGestureRecognizer(tap)

        drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.maximumNumberOfTouches = 1
        drag.delegate = self
        scrollView.addGestureRecognizer(drag)

        penDrag = UIPanGestureRecognizer(target: self, action: #selector(penDragged(_:)))
        penDrag.minimumNumberOfTouches = 1
        penDrag.maximumNumberOfTouches = 1
        penDrag.delegate = self
        scrollView.addGestureRecognizer(penDrag)

        browseSwipePan = UIPanGestureRecognizer(target: self, action: #selector(browseSwiped(_:)))
        browseSwipePan.minimumNumberOfTouches = 1
        browseSwipePan.maximumNumberOfTouches = 1
        browseSwipePan.delegate = self
        addGestureRecognizer(browseSwipePan)
        scrollView.panGestureRecognizer.require(toFail: browseSwipePan)

        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let twoFingers = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            twoFingers.direction = direction
            twoFingers.numberOfTouchesRequired = 2
            twoFingers.delegate = self
            scrollView.addGestureRecognizer(twoFingers)
            twoFingerSwipes.append(twoFingers)
        }
        updateGestureMode()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func updateGestureMode() {
        dragStart = nil
        dragRect = nil
        activeStrokePoints.removeAll()
        scrollView.panGestureRecognizer.minimumNumberOfTouches = (mode == .browse) ? 1 : 2
        drag.isEnabled = (mode == .comment)
        penDrag.isEnabled = (mode == .pen)
        browseSwipePan.isEnabled = turnsPages && mode == .browse
        twoFingerSwipes.forEach { $0.isEnabled = turnsPages && mode != .browse }
        switch mode {
        case .browse:
            imageView.accessibilityHint = turnsPages
                ? "Swipe left or right to switch images, or pinch to zoom."
                : "Pinch to zoom."
        case .comment:
            imageView.accessibilityHint = "Tap to mark a spot, or drag to mark an area."
        case .pen:
            imageView.accessibilityHint = "Drag with one finger to draw."
        }
        overlay.setNeedsDisplay()
    }

    func show(_ newImage: UIImage?, pageKey: Int) {
        if pageKey == pendingCommittedPageKey {
            pendingCommittedPageKey = nil
        }
        guard newImage !== image || pageKey != currentPageKey else { return }
        let oldKey = currentPageKey
        let oldImage = image
        let samePage = (oldKey == pageKey && image != nil && newImage != nil)
        currentPageKey = pageKey
        image = newImage
        imageView.image = newImage
        // Pixel art / small sprites scale with nearest-neighbor (like CSS `image-rendering: pixelated`)
        // instead of bilinear blur; larger photos keep smooth filtering.
        imageView.layer.magnificationFilter = (newImage?.prefersNearestNeighborScaling == true) ? .nearest : .linear
        imageView.layer.minificationFilter = .trilinear
        if !samePage {
            dragStart = nil
            dragRect = nil
            activeStrokePoints.removeAll()
        }
        refit(keepingZoom: samePage)

        // Programmatic page turn (Prev/Next buttons): slide the old image out and the new image in.
        if !samePage, let oldKey, oldKey != pageKey, let oldImage, !isAnimatingTurn, !isSwiping, bounds.width > 0 {
            let offset = pageKey > oldKey ? 1 : -1
            animateProgrammaticTransition(from: oldImage, offset: offset)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isSwiping && !isAnimatingTurn else { return }
        scrollView.frame = bounds
        overlay.frame = bounds
        layoutNeighborSlides()
        if bounds.size != fittedFor { refit(keepingZoom: true) }
    }

    private func layoutNeighborSlides() {
        let step = bounds.width + pageGap
        previousSlide.transform = .identity
        nextSlide.transform = .identity
        previousSlide.frame = CGRect(x: -step, y: 0, width: bounds.width, height: bounds.height)
        nextSlide.frame = CGRect(x: step, y: 0, width: bounds.width, height: bounds.height)
    }

    private func applySlideTranslation(_ dx: CGFloat) {
        let transform = CGAffineTransform(translationX: dx, y: 0)
        scrollView.transform = transform
        overlay.transform = transform
        previousSlide.transform = transform
        nextSlide.transform = transform
    }

    private func resetSlideViews() {
        scrollView.transform = .identity
        overlay.transform = .identity
        previousSlide.transform = .identity
        nextSlide.transform = .identity
        previousSlide.isHidden = true
        nextSlide.isHidden = true
        layoutNeighborSlides()
    }

    private func rubberBand(_ distance: CGFloat) -> CGFloat {
        let limit = max(bounds.width * 0.35, 1)
        return (distance * limit) / (distance + limit * 2.2)
    }

    private func clampedSlideOffset(for rawX: CGFloat) -> CGFloat {
        if rawX > 0 && !canTurnPrevious { return rubberBand(rawX) }
        if rawX < 0 && !canTurnNext { return -rubberBand(-rawX) }
        return rawX
    }

    @objc private func browseSwiped(_ gesture: UIPanGestureRecognizer) {
        guard mode == .browse, turnsPages, !isAnimatingTurn else { return }
        switch gesture.state {
        case .began:
            isSwiping = true
            pendingCommittedPageKey = nil
            onBeginSwipe()
            layoutNeighborSlides()
            previousSlide.image = previousImage
            nextSlide.image = nextImage
            previousSlide.isHidden = !canTurnPrevious
            nextSlide.isHidden = !canTurnNext
        case .changed:
            if gesture.numberOfTouches > 1 || (scrollView.pinchGestureRecognizer?.state == .began || scrollView.pinchGestureRecognizer?.state == .changed) {
                cancelBrowseSwipe()
                return
            }
            let dx = clampedSlideOffset(for: gesture.translation(in: self).x)
            applySlideTranslation(dx)
        case .ended:
            let rawX = gesture.translation(in: self).x
            let vx = gesture.velocity(in: self).x
            let threshold = bounds.width * 0.25
            let commitNext = canTurnNext && (rawX < -threshold || (vx < -450 && rawX < -16))
            let commitPrev = canTurnPrevious && (rawX > threshold || (vx > 450 && rawX > 16))
            if commitNext {
                finishTurn(offset: 1, velocityX: vx)
            } else if commitPrev {
                finishTurn(offset: -1, velocityX: vx)
            } else {
                cancelBrowseSwipe()
            }
        default:
            cancelBrowseSwipe()
        }
    }

    private func cancelBrowseSwipe() {
        isSwiping = false
        isAnimatingTurn = true
        UIView.animate(
            withDuration: 0.26,
            delay: 0,
            usingSpringWithDamping: 0.88,
            initialSpringVelocity: 0.4,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.applySlideTranslation(0)
        } completion: { _ in
            self.isAnimatingTurn = false
            self.resetSlideViews()
        }
    }

    private func finishTurn(offset: Int, velocityX: CGFloat) {
        guard (offset > 0 && canTurnNext) || (offset < 0 && canTurnPrevious) else {
            cancelBrowseSwipe()
            return
        }
        isSwiping = false
        isAnimatingTurn = true
        let step = bounds.width + pageGap
        let targetX: CGFloat = offset > 0 ? -step : step
        let remaining = max(1, abs(targetX - scrollView.transform.tx))
        let springVelocity = min(max(abs(velocityX) / remaining, 0), 3.0)
        let landedImage = offset > 0 ? nextImage : previousImage

        UIView.animate(
            withDuration: 0.28,
            delay: 0,
            usingSpringWithDamping: 0.94,
            initialSpringVelocity: springVelocity,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.applySlideTranslation(targetX)
        } completion: { _ in
            let nextKey = (self.currentPageKey ?? 0) + offset
            self.pendingCommittedPageKey = nextKey
            self.currentPageKey = nextKey
            self.image = landedImage
            self.imageView.image = landedImage
            self.imageView.layer.magnificationFilter = (landedImage?.prefersNearestNeighborScaling == true) ? .nearest : .linear
            self.imageView.layer.minificationFilter = .trilinear
            self.marks = []
            self.strokes = []
            self.dragStart = nil
            self.dragRect = nil
            self.activeStrokePoints.removeAll()
            self.isAnimatingTurn = false
            self.resetSlideViews()
            self.refit(keepingZoom: false)
            self.onTurn(offset)
        }
    }

    private func animateTurn(by offset: Int) {
        guard !isAnimatingTurn, !isSwiping,
              (offset > 0 && canTurnNext) || (offset < 0 && canTurnPrevious),
              bounds.width > 0 else {
            onTurn(offset)
            return
        }
        onBeginSwipe()
        layoutNeighborSlides()
        previousSlide.image = previousImage
        nextSlide.image = nextImage
        previousSlide.isHidden = offset > 0
        nextSlide.isHidden = offset < 0
        finishTurn(offset: offset, velocityX: offset > 0 ? -600 : 600)
    }

    private func animateProgrammaticTransition(from oldImage: UIImage, offset: Int) {
        isAnimatingTurn = true
        let step = bounds.width + pageGap
        let outgoing = offset > 0 ? previousSlide : nextSlide
        let other = offset > 0 ? nextSlide : previousSlide
        other.isHidden = true
        outgoing.image = oldImage
        outgoing.transform = .identity
        outgoing.frame = bounds
        outgoing.isHidden = false

        let incomingStart: CGFloat = offset > 0 ? step : -step
        scrollView.transform = CGAffineTransform(translationX: incomingStart, y: 0)
        overlay.transform = CGAffineTransform(translationX: incomingStart, y: 0)

        UIView.animate(
            withDuration: 0.26,
            delay: 0,
            usingSpringWithDamping: 0.94,
            initialSpringVelocity: 0.6,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.scrollView.transform = .identity
            self.overlay.transform = .identity
            outgoing.transform = CGAffineTransform(translationX: -incomingStart, y: 0)
        } completion: { _ in
            self.isAnimatingTurn = false
            self.resetSlideViews()
            self.previousSlide.image = self.previousImage
            self.nextSlide.image = self.nextImage
        }
    }

    /// Fits the picture to the space, keeping any zoom and where it was looking (the keyboard
    /// shrinks the space while a note is typed).
    private func refit(keepingZoom: Bool) {
        fittedFor = bounds.size
        guard let image, image.size.width > 0, image.size.height > 0, bounds.width > 24, bounds.height > 24 else {
            overlay.setNeedsDisplay()
            return
        }
        let zoom = keepingZoom ? scrollView.zoomScale : 1
        let focus = keepingZoom && imageView.bounds.width > 0 ? visibleCenter() : CGPoint(x: 0.5, y: 0.5)
        scrollView.zoomScale = 1
        let room = bounds.insetBy(dx: 12, dy: 12).size
        let scale = min(room.width / image.size.width, room.height / image.size.height)
        let size = CGSize(width: floor(image.size.width * scale), height: floor(image.size.height * scale))
        imageView.frame = CGRect(origin: .zero, size: size)
        imageView.layer.shadowPath = UIBezierPath(rect: CGRect(origin: .zero, size: size)).cgPath
        scrollView.contentSize = size
        centerContent()
        if zoom > 1.01 {
            scrollView.zoomScale = zoom
            look(at: focus)
        }
        overlay.setNeedsDisplay()
        reportFrame()
    }

    private func visibleCenter() -> CGPoint {
        normalized(scrollView.convert(CGPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY), to: imageView))
    }

    private func look(at point: CGPoint) {
        let target = CGPoint(x: point.x * imageView.frame.width, y: point.y * imageView.frame.height)
        let inset = scrollView.contentInset
        let maxX = max(-inset.left, scrollView.contentSize.width + inset.right - scrollView.bounds.width)
        let maxY = max(-inset.top, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
        scrollView.contentOffset = CGPoint(x: min(max(target.x - scrollView.bounds.width / 2, -inset.left), maxX),
                                           y: min(max(target.y - scrollView.bounds.height / 2, -inset.top), maxY))
    }

    private func centerContent() {
        let dx = max(0, (scrollView.bounds.width - scrollView.contentSize.width) / 2)
        let dy = max(0, (scrollView.bounds.height - scrollView.contentSize.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerContent(); overlay.setNeedsDisplay(); reportFrame() }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { overlay.setNeedsDisplay(); reportFrame() }

    /// Tells SwiftUI where the picture is now (after the update that moved it).
    private func reportFrame() {
        guard let frame = pictureFrame, frame != reportedFrame else { return }
        reportedFrame = frame
        DispatchQueue.main.async { [weak self] in self?.onFrame(frame) }
    }

    /// The picture's frame on screen, in the overlay's coordinates.
    fileprivate var pictureFrame: CGRect? {
        image == nil ? nil : imageView.convert(imageView.bounds, to: overlay)
    }

    private func normalized(_ point: CGPoint) -> CGPoint {
        let size = imageView.bounds.size
        guard size.width > 0, size.height > 0 else { return .zero }
        return CGPoint(x: min(max(point.x / size.width, 0), 1), y: min(max(point.y / size.height, 0), 1))
    }

    /// The numbered badge under a touch, if any; the newest is on top.
    private func badge(at point: CGPoint) -> Int? {
        guard let frame = pictureFrame else { return nil }
        for (index, rect) in marks.enumerated().reversed() {
            let center = CGPoint(x: frame.minX + rect.minX * frame.width, y: frame.minY + rect.minY * frame.height)
            if hypot(center.x - point.x, center.y - point.y) <= 22 { return index }
        }
        return nil
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard image != nil else { return }
        if let index = badge(at: gesture.location(in: overlay)) { onSelect(index); return }
        let point = gesture.location(in: imageView)
        guard imageView.bounds.contains(point) else { return }
        switch mode {
        case .browse:
            return
        case .comment:
            onMark(CGRect(origin: normalized(point), size: .zero))
        case .pen:
            let normalizedPoint = normalized(point)
            onStroke([normalizedPoint, normalizedPoint])
        }
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard mode == .comment else { return }
        let point = gesture.location(in: imageView)
        switch gesture.state {
        case .began, .changed:
            if gesture.state == .began {
                // Where the finger came down, before the drag was recognized.
                let moved = gesture.translation(in: imageView)
                let start = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
                dragStart = image != nil && imageView.bounds.contains(start) ? normalized(start) : nil
            }
            // A second finger means pinching, not marking.
            if let pinch = scrollView.pinchGestureRecognizer, pinch.state == .began || pinch.state == .changed {
                gesture.isEnabled = false
                gesture.isEnabled = true
                return
            }
            guard let start = dragStart else { return }
            let end = normalized(point)
            dragRect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                              width: abs(end.x - start.x), height: abs(end.y - start.y))
            overlay.setNeedsDisplay()
        case .ended:
            if let start = dragStart, let rect = dragRect {
                onMark(ReviewNotes.isPoint(rect) ? CGRect(origin: start, size: .zero) : rect)
            }
            dragStart = nil
            dragRect = nil
            overlay.setNeedsDisplay()
        default:
            dragStart = nil
            dragRect = nil
            overlay.setNeedsDisplay()
        }
    }

    @objc private func penDragged(_ gesture: UIPanGestureRecognizer) {
        guard mode == .pen else { return }
        let point = gesture.location(in: imageView)
        switch gesture.state {
        case .began:
            let moved = gesture.translation(in: imageView)
            let start = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
            guard image != nil, imageView.bounds.insetBy(dx: -12, dy: -12).contains(start) else {
                activeStrokePoints.removeAll()
                return
            }
            activeStrokePoints = [normalized(start), normalized(point)]
            overlay.setNeedsDisplay()
        case .changed:
            if let pinch = scrollView.pinchGestureRecognizer, pinch.state == .began || pinch.state == .changed {
                activeStrokePoints.removeAll()
                gesture.isEnabled = false
                gesture.isEnabled = true
                overlay.setNeedsDisplay()
                return
            }
            guard let last = activeStrokePoints.last else { return }
            let next = normalized(point)
            if hypot(next.x - last.x, next.y - last.y) >= 0.0015 {
                activeStrokePoints.append(next)
                overlay.setNeedsDisplay()
            }
        case .ended:
            let finished = activeStrokePoints
            activeStrokePoints.removeAll()
            overlay.setNeedsDisplay()
            if !finished.isEmpty { onStroke(finished) }
        default:
            activeStrokePoints.removeAll()
            overlay.setNeedsDisplay()
        }
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        guard scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01 else { return }
        animateTurn(by: gesture.direction == .left ? 1 : -1)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === browseSwipePan {
            guard mode == .browse, turnsPages, !isAnimatingTurn,
                  scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01 else { return false }
            let velocity = browseSwipePan.velocity(in: self)
            return abs(velocity.x) > abs(velocity.y)
        }
        if twoFingerSwipes.contains(where: { $0 === gestureRecognizer }) {
            return mode != .browse && turnsPages && scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === drag || gestureRecognizer === penDrag {
            return other === scrollView.pinchGestureRecognizer
        }
        if gestureRecognizer === browseSwipePan {
            return other === scrollView.pinchGestureRecognizer
        }
        return twoFingerSwipes.contains { $0 === gestureRecognizer }
    }
}

/// Draws pen strokes and numbered marks above the zoomed picture at screen size, so badges stay sharp and touchable.
private final class ReviewMarksOverlay: UIView {
    weak var canvas: ReviewCanvasView?

    override func draw(_ rect: CGRect) {
        guard let canvas, let frame = canvas.pictureFrame, let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.clip(to: frame)
        ReviewRendering.drawStrokes(canvas.strokes, in: frame, context: context)
        if !canvas.activeStrokePoints.isEmpty {
            let liveStroke = ReviewStroke(page: nil, colorID: "", points: canvas.activeStrokePoints, widthRatio: canvas.penWidthRatio)
            ReviewRendering.drawStrokePath(liveStroke.points, color: canvas.penColor, widthRatio: liveStroke.widthRatio, in: frame, context: context)
        }
        context.restoreGState()

        context.saveGState()
        context.clip(to: frame.insetBy(dx: -14, dy: -14))
        ReviewRendering.draw(canvas.marks, in: frame, badge: 13, line: 2, font: 13,
                             highlighted: canvas.highlighted, context: context)
        if let drag = canvas.dragRect {
            let box = CGRect(x: frame.minX + drag.minX * frame.width, y: frame.minY + drag.minY * frame.height,
                             width: drag.width * frame.width, height: drag.height * frame.height)
            context.setStrokeColor(ReviewRendering.color.cgColor)
            context.setLineWidth(2)
            context.setLineDash(phase: 0, lengths: [6, 4])
            context.stroke(box)
        }
        context.restoreGState()
    }
}

// MARK: - Drawing

enum ReviewRendering {
    static let color = UIColor.systemOrange

    /// Smooth freehand pen strokes scaled proportionally to the picture frame.
    static func drawStrokes(_ strokes: [ReviewStroke], in frame: CGRect, context: CGContext) {
        for stroke in strokes {
            drawStrokePath(stroke.points, color: stroke.uiColor, widthRatio: stroke.widthRatio, in: frame, context: context)
        }
    }

    static func drawStrokePath(_ points: [CGPoint], color: UIColor, widthRatio: CGFloat, in frame: CGRect, context: CGContext) {
        guard !points.isEmpty else { return }
        let lineWidth = max(2, max(frame.width, frame.height) * widthRatio)
        let mapped = points.map { CGPoint(x: frame.minX + $0.x * frame.width, y: frame.minY + $0.y * frame.height) }
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineDash(phase: 0, lengths: [])
        if mapped.count == 1 || (mapped.count == 2 && hypot(mapped[1].x - mapped[0].x, mapped[1].y - mapped[0].y) < 0.5) {
            let center = mapped[0]
            let r = lineWidth / 2
            context.setFillColor(color.cgColor)
            context.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: lineWidth, height: lineWidth))
            context.restoreGState()
            return
        }
        let path = CGMutablePath()
        path.move(to: mapped[0])
        if mapped.count == 2 {
            path.addLine(to: mapped[1])
        } else {
            for idx in 1..<(mapped.count - 1) {
                let mid = CGPoint(x: (mapped[idx].x + mapped[idx + 1].x) / 2,
                                  y: (mapped[idx].y + mapped[idx + 1].y) / 2)
                path.addQuadCurve(to: mid, control: mapped[idx])
            }
            path.addLine(to: mapped[mapped.count - 1])
        }
        context.addPath(path)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.strokePath()
        context.restoreGState()
    }

    /// Numbered marks: boxes for areas, a badge at each area's top-left corner or on each spot.
    static func draw(_ marks: [CGRect], in frame: CGRect, badge radius: CGFloat, line: CGFloat, font size: CGFloat,
                     highlighted: Int? = nil, context: CGContext) {
        for (index, mark) in marks.enumerated() {
            let rect = CGRect(x: frame.minX + mark.minX * frame.width, y: frame.minY + mark.minY * frame.height,
                              width: mark.width * frame.width, height: mark.height * frame.height)
            let emphasized = index == highlighted
            if !ReviewNotes.isPoint(mark) {
                context.setFillColor(color.withAlphaComponent(emphasized ? 0.2 : 0.12).cgColor)
                context.fill(rect)
                let width = emphasized ? line * 1.75 : line
                context.setStrokeColor(color.cgColor)
                context.setLineWidth(width)
                context.setLineDash(phase: 0, lengths: [])
                context.stroke(rect.insetBy(dx: width / 2, dy: width / 2))
            }
            let center = CGPoint(x: rect.minX, y: rect.minY)
            let circle = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            if emphasized {
                context.setFillColor(color.withAlphaComponent(0.35).cgColor)
                context.fillEllipse(in: circle.insetBy(dx: -radius * 0.45, dy: -radius * 0.45))
            }
            context.setFillColor(color.cgColor)
            context.fillEllipse(in: circle)
            let ring = radius * 0.11
            context.setStrokeColor(UIColor.white.cgColor)
            context.setLineWidth(ring)
            context.strokeEllipse(in: circle.insetBy(dx: ring / 2, dy: ring / 2))
            let label = NSAttributedString(string: "\(index + 1)", attributes: [
                .font: UIFont.systemFont(ofSize: size, weight: .bold), .foregroundColor: UIColor.white,
            ])
            let labelSize = label.size()
            UIGraphicsPushContext(context)
            label.draw(at: CGPoint(x: center.x - labelSize.width / 2, y: center.y - labelSize.height / 2))
            UIGraphicsPopContext()
        }
    }

    /// A separate marked-up image at source resolution, with legible marks on tiny sprites.
    static func annotated(_ image: UIImage, marks: [CGRect], strokes: [ReviewStroke] = []) -> UIImage {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let edge = max(pixels.width, pixels.height)
        guard edge > 0 else { return image }
        let pixelCrisp = image.prefersNearestNeighborScaling
        let target: CGSize
        if pixelCrisp {
            // Integer nearest-neighbor upscale so pixel art stays sharp and badges/strokes stay legible.
            let upscale = max(1, Int((1024 / edge).rounded(.up)))
            target = CGSize(width: (pixels.width * CGFloat(upscale)).rounded(),
                            height: (pixels.height * CGFloat(upscale)).rounded())
        } else {
            target = pixels
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { context in
            let frame = CGRect(origin: .zero, size: target)
            context.cgContext.interpolationQuality = pixelCrisp ? .none : .high
            image.draw(in: frame)
            context.cgContext.interpolationQuality = .high
            if !strokes.isEmpty {
                drawStrokes(strokes, in: frame, context: context.cgContext)
            }
            // As on the Mac (a thousandth of the long side), but legible on small images too.
            let unit = max(max(target.width, target.height) / 1000, 1)
            draw(marks, in: frame, badge: 24 * unit, line: 4 * unit, font: 26 * unit, context: context.cgContext)
        }
    }

    /// A PDF page as a picture with its long side `longSide` pixels, as the viewer shows it
    /// (crop box, rotation and annotations).
    static func page(_ page: PDFPage, longSide: CGFloat) -> UIImage {
        let box = page.bounds(for: .cropBox)
        let turned = abs(page.rotation) % 180 == 90
        let size = turned ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width > 0, size.height > 0 else { return UIImage() }
        let scale = longSide / max(size.width, size.height)
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: target))
            let cg = context.cgContext
            // PDF space has its origin at the bottom left; draw(with:to:) applies the rotation.
            cg.translateBy(x: 0, y: target.height)
            cg.scaleBy(x: target.width / size.width, y: -target.height / size.height)
            page.draw(with: .cropBox, to: cg)
        }
    }

    /// New markup is always lossless, even on a large image.
    static func pending(_ image: UIImage, name: String) -> PendingImage? {
        guard let data = image.pngData() else { return nil }
        return PendingImage(preview: image, upload: .init(name: name, data: data))
    }
}

extension UIImage {
    /// True for low-resolution pixel art / sprites / icons that should scale with nearest-neighbor
    /// filtering (like CSS `image-rendering: pixelated`) instead of bilinear blur.
    var prefersNearestNeighborScaling: Bool {
        let width = cgImage.map { CGFloat($0.width) } ?? (size.width * scale)
        let height = cgImage.map { CGFloat($0.height) } ?? (size.height * scale)
        let longest = max(width, height)
        return longest > 0 && longest <= 512
    }
}

private extension View {
    /// On the closed Duo, iOS 27 puts a sheet's title bar away as the keyboard comes up, Done with it.
    @ViewBuilder func keepsBarWhileTyping() -> some View {
        if #available(iOS 27, *) { toolbarMinimizationBehavior(.never, for: .navigationBar) } else { self }
    }
}

/// Keeps the field being typed in above the keyboard, in a sheet that starts half height: iOS grows
/// the sheet for the keyboard but leaves a field near the bottom behind it on the closed Duo.
/// The focus is its own: a sheet's fields don't reach the focus of the view presenting it.
private struct AboveKeyboard: ViewModifier {
    let id: String
    let scroll: ScrollViewProxy
    @FocusState private var typing: Bool

    func body(content: Content) -> some View {
        content
            .focused($typing)
            .id(id)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                guard typing else { return }
                Task { // once the sheet has grown
                    try? await Task.sleep(for: .milliseconds(400))
                    if typing { withAnimation { scroll.scrollTo(id, anchor: .bottom) } }
                }
            }
    }
}
