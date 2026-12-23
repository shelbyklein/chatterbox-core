import SwiftUI
import UIKit

struct DeckKeyEvent {
    let key: String
    let code: String
    let vk: Int
    let text: String?
    let modifiers: Int
}

struct MultiTouchKeyboardView: UIViewRepresentable {
    let enabled: Bool
    let onKey: (DeckKeyEvent) -> Void
    let onDictate: () -> Void

    func makeUIView(context: Context) -> KeyboardSurfaceView {
        let view = KeyboardSurfaceView()
        view.onKey = onKey
        view.onDictate = onDictate
        view.isUserInteractionEnabled = enabled
        view.alpha = enabled ? 1.0 : 0.45
        return view
    }

    func updateUIView(_ uiView: KeyboardSurfaceView, context: Context) {
        uiView.onKey = onKey
        uiView.onDictate = onDictate
        uiView.isUserInteractionEnabled = enabled
        uiView.alpha = enabled ? 1.0 : 0.45
    }

    static func dismantleUIView(_ uiView: KeyboardSurfaceView, coordinator: ()) {
        uiView.stopAutoRepeat()
    }
}

final class KeyboardSurfaceView: UIView {
    var onKey: (DeckKeyEvent) -> Void = { _ in }
    var onDictate: () -> Void = {}

    private enum Page { case letters, numbers, symbols }

    private enum KeyKind {
        case letter(String, vk: Int)
        case symbol(String, code: String, vk: Int)
        case shift
        case backspace
        case switchPage(label: String, to: Page)
        case tab
        case space
        case dictate
        case enter
    }

    private struct PlacedKey {
        let id: String
        let rect: CGRect
        let kind: KeyKind
    }

    private static let letterRow1: [(String, Int)] = [
        ("q", 81), ("w", 87), ("e", 69), ("r", 82), ("t", 84),
        ("y", 89), ("u", 85), ("i", 73), ("o", 79), ("p", 80),
    ]
    private static let letterRow2: [(String, Int)] = [
        ("a", 65), ("s", 83), ("d", 68), ("f", 70), ("g", 71),
        ("h", 72), ("j", 74), ("k", 75), ("l", 76),
    ]
    private static let letterRow3: [(String, Int)] = [
        ("z", 90), ("x", 88), ("c", 67), ("v", 86), ("b", 66), ("n", 78), ("m", 77),
    ]

    private static let numberRow1: [(String, String, Int)] = [
        ("1", "Digit1", 49), ("2", "Digit2", 50), ("3", "Digit3", 51), ("4", "Digit4", 52), ("5", "Digit5", 53),
        ("6", "Digit6", 54), ("7", "Digit7", 55), ("8", "Digit8", 56), ("9", "Digit9", 57), ("0", "Digit0", 48),
    ]
    private static let numberRow2: [(String, String, Int)] = [
        ("-", "Minus", 189), ("/", "Slash", 191), (":", "Semicolon", 186), (";", "Semicolon", 186),
        ("(", "Digit9", 57), (")", "Digit0", 48), ("$", "Digit4", 52), ("&", "Digit7", 55),
        ("@", "Digit2", 50), ("\"", "Quote", 222),
    ]
    private static let symbolRow1: [(String, String, Int)] = [
        ("[", "BracketLeft", 219), ("]", "BracketRight", 221), ("{", "BracketLeft", 219), ("}", "BracketRight", 221),
        ("#", "Digit3", 51), ("%", "Digit5", 53), ("^", "Digit6", 54), ("*", "Digit8", 56),
        ("+", "Equal", 187), ("=", "Equal", 187),
    ]
    private static let symbolRow2: [(String, String, Int)] = [
        ("_", "Minus", 189), ("\\", "Backslash", 220), ("|", "Backslash", 220), ("~", "Backquote", 192),
        ("<", "Comma", 188), (">", "Period", 190), ("€", "Euro", 0), ("£", "Pound", 0),
        ("¥", "Yen", 0), ("•", "Bullet", 0),
    ]
    private static let punctRow3: [(String, String, Int)] = [
        (".", "Period", 190), (",", "Comma", 188), ("?", "Slash", 191), ("!", "Digit1", 49), ("'", "Quote", 222),
    ]

    private var page: Page = .letters
    private var placed: [PlacedKey] = []
    private var activeTouches: [UITouch: String] = [:]
    private var shiftHeld = false
    private var shiftSticky = false
    private var shiftUsedWhileHeld = false
    private var capsLock = false
    private var lastShiftTapAt = Date.distantPast

    private var repeatDelayTimer: Timer?
    private var repeatTimer: Timer?
    private var repeatingKeyID: String?

    /// Cached unpressed keyboard bitmap + fonts/symbols so key press/release blits the base
    /// image and only rasterizes the single active keycap inside its dirty rect.
    private var cachedBaseImage: UIImage?
    private var cachedBaseKey: String?
    private var cachedFontsHeight: CGFloat = 0
    private var cachedLetterFont = UIFont.systemFont(ofSize: 20, weight: .regular)
    private var cachedLabelFont = UIFont.systemFont(ofSize: 15, weight: .regular)
    private var cachedSymbols: [String: UIImage] = [:]

    private let haptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        contentMode = .redraw
        haptic.prepare()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var isUppercase: Bool {
        shiftHeld || shiftSticky || capsLock
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        rebuildLayout()
        setNeedsDisplay()
    }

    /// Replicates the exact measured native iOS 27 Duo portrait keyboard geometry:
    /// 4 equal rows (103px keys / 31px gaps), 2.77% side margins, 8.12% key width, 1.47% gap.
    private func rebuildLayout() {
        placed.removeAll()
        let W = bounds.width
        let H = bounds.height
        guard W > 10, H > 10 else { return }

        let gapY = H * (31.0 / 505.0)
        let rowH = (H - gapY * 3.0) / 4.0
        let y0: CGFloat = 0
        let y1 = rowH + gapY
        let y2 = (rowH + gapY) * 2
        let y3 = (rowH + gapY) * 3

        let marginX = W * 0.0277
        let gapX = W * 0.0147
        let keyW = (W - 2 * marginX - 9 * gapX) / 10.0
        let pitch = keyW + gapX

        switch page {
        case .letters:
            // Row 1: q..p (10 keys)
            for (i, (ch, vk)) in Self.letterRow1.enumerated() {
                let x = marginX + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "L_\(ch)", rect: CGRect(x: x, y: y0, width: keyW, height: rowH), kind: .letter(ch, vk: vk)))
            }
            // Row 2: a..l (9 keys, exact half-pitch inset)
            let row2Start = marginX + pitch * 0.5
            for (i, (ch, vk)) in Self.letterRow2.enumerated() {
                let x = row2Start + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "L_\(ch)", rect: CGRect(x: x, y: y1, width: keyW, height: rowH), kind: .letter(ch, vk: vk)))
            }
            // Row 3: Shift + z..m + Backspace (exact native alignment: z directly under s, m under k)
            let actionW = W * 0.1098
            placed.append(PlacedKey(id: "Shift", rect: CGRect(x: marginX, y: y2, width: actionW, height: rowH), kind: .shift))
            let row3Start = marginX + pitch * 1.5
            for (i, (ch, vk)) in Self.letterRow3.enumerated() {
                let x = row3Start + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "L_\(ch)", rect: CGRect(x: x, y: y2, width: keyW, height: rowH), kind: .letter(ch, vk: vk)))
            }
            placed.append(PlacedKey(id: "Backspace", rect: CGRect(x: W - marginX - actionW, y: y2, width: actionW, height: rowH), kind: .backspace))

        case .numbers, .symbols:
            let r1 = (page == .numbers) ? Self.numberRow1 : Self.symbolRow1
            let r2 = (page == .numbers) ? Self.numberRow2 : Self.symbolRow2
            for (i, (ch, code, vk)) in r1.enumerated() {
                let x = marginX + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "S1_\(i)", rect: CGRect(x: x, y: y0, width: keyW, height: rowH), kind: .symbol(ch, code: code, vk: vk)))
            }
            for (i, (ch, code, vk)) in r2.enumerated() {
                let x = marginX + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "S2_\(i)", rect: CGRect(x: x, y: y1, width: keyW, height: rowH), kind: .symbol(ch, code: code, vk: vk)))
            }
            let actionW = W * 0.1098
            let toggleLabel = (page == .numbers) ? "#+=" : "123"
            let toggleTarget: Page = (page == .numbers) ? .symbols : .numbers
            placed.append(PlacedKey(id: "SubPage", rect: CGRect(x: marginX, y: y2, width: actionW, height: rowH), kind: .switchPage(label: toggleLabel, to: toggleTarget)))
            let innerLeft = marginX + actionW + gapX * 1.6
            let innerRight = W - marginX - actionW - gapX * 1.6
            let punctW = (innerRight - innerLeft - gapX * 4.0) / 5.0
            for (i, (ch, code, vk)) in Self.punctRow3.enumerated() {
                let x = innerLeft + CGFloat(i) * (punctW + gapX)
                placed.append(PlacedKey(id: "P_\(i)", rect: CGRect(x: x, y: y2, width: punctW, height: rowH), kind: .symbol(ch, code: code, vk: vk)))
            }
            placed.append(PlacedKey(id: "Backspace", rect: CGRect(x: W - marginX - actionW, y: y2, width: actionW, height: rowH), kind: .backspace))
        }

        // Row 4: exact native 5-key bottom row (123/ABC | Tab | Space | Mic | Return)
        let pageLabel = (page == .letters) ? "123" : "ABC"
        let pageTarget: Page = (page == .letters) ? .numbers : .letters
        placed.append(PlacedKey(id: "Page", rect: CGRect(x: W * 0.0277, y: y3, width: W * 0.1194, height: rowH), kind: .switchPage(label: pageLabel, to: pageTarget)))
        placed.append(PlacedKey(id: "Tab", rect: CGRect(x: W * 0.1620, y: y3, width: W * 0.0753, height: rowH), kind: .tab))
        placed.append(PlacedKey(id: "Space", rect: CGRect(x: W * 0.2516, y: y3, width: W * 0.4961, height: rowH), kind: .space))
        placed.append(PlacedKey(id: "Dictate", rect: CGRect(x: W * 0.7626, y: y3, width: W * 0.0746, height: rowH), kind: .dictate))
        placed.append(PlacedKey(id: "Enter", rect: CGRect(x: W * 0.8522, y: y3, width: W * 0.1201, height: rowH), kind: .enter))
    }

    private func updateFontCache(rowH: CGFloat) {
        guard abs(rowH - cachedFontsHeight) > 0.25 else { return }
        cachedFontsHeight = rowH
        cachedLetterFont = UIFont.systemFont(ofSize: max(20, rowH * 0.47), weight: .regular)
        cachedLabelFont = UIFont.systemFont(ofSize: max(15, rowH * 0.33), weight: .regular)
        cachedSymbols.removeAll()
    }

    private func baseCacheKey() -> String {
        "\(Int(bounds.width.rounded()))x\(Int(bounds.height.rounded()))|\(page)|\(isUppercase)|\(capsLock)"
    }

    private func ensureBaseImage() -> UIImage? {
        guard bounds.width > 10, bounds.height > 10 else { return nil }
        let key = baseCacheKey()
        if let cachedBaseImage, cachedBaseKey == key { return cachedBaseImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = contentScaleFactor > 0 ? contentScaleFactor : UIScreen.main.scale
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: bounds.size, format: format).image { rendererCtx in
            let ctx = rendererCtx.cgContext
            for item in placed {
                drawKey(item, pressed: false, in: ctx)
            }
        }
        cachedBaseImage = rendered
        cachedBaseKey = key
        return rendered
    }

    private func drawKey(_ item: PlacedKey, pressed: Bool, in ctx: CGContext) {
        let radius = min(13.0, item.rect.height * 0.24)
        let path = UIBezierPath(roundedRect: item.rect, cornerRadius: radius)

        let fillColor: UIColor
        let fgColor: UIColor
        switch item.kind {
        case .letter, .symbol, .space:
            fillColor = pressed ? UIColor(white: 0.44, alpha: 1) : UIColor(white: 0.275, alpha: 1)
            fgColor = .white
        case .shift:
            if isUppercase {
                fillColor = pressed ? UIColor(white: 0.80, alpha: 1) : UIColor(white: 0.94, alpha: 1)
                fgColor = .black
            } else {
                fillColor = pressed ? UIColor(white: 0.36, alpha: 1) : UIColor(white: 0.19, alpha: 1)
                fgColor = .white
            }
        case .backspace, .switchPage, .tab, .dictate, .enter:
            fillColor = pressed ? UIColor(white: 0.36, alpha: 1) : UIColor(white: 0.19, alpha: 1)
            fgColor = .white
        }

        ctx.saveGState()
        // Subtle iOS keycap drop shadow
        ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 0.5, color: UIColor.black.withAlphaComponent(0.45).cgColor)
        fillColor.setFill()
        path.fill()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        // Crisp hairline glass rim
        UIColor.white.withAlphaComponent(pressed ? 0.22 : 0.07).setStroke()
        path.lineWidth = 0.75
        path.stroke()

        let rowH = item.rect.height
        updateFontCache(rowH: rowH)
        let symbolSize = max(17, rowH * 0.38)

        switch item.kind {
        case .letter(let ch, _):
            drawCentered(isUppercase ? ch.uppercased() : ch, in: item.rect, font: cachedLetterFont, color: fgColor)
        case .symbol(let ch, _, _):
            drawCentered(ch, in: item.rect, font: cachedLetterFont, color: fgColor)
        case .shift:
            let name = capsLock ? "capslock.fill" : (isUppercase ? "shift.fill" : "shift")
            drawSymbol(name, in: item.rect, pointSize: symbolSize, color: fgColor)
        case .backspace:
            drawSymbol(pressed ? "delete.left.fill" : "delete.left", in: item.rect, pointSize: symbolSize, color: fgColor)
        case .switchPage(let label, _):
            drawCentered(label, in: item.rect, font: cachedLabelFont, color: fgColor)
        case .tab:
            drawSymbol("arrow.right.to.line", in: item.rect, pointSize: symbolSize * 0.88, color: fgColor)
        case .space:
            break
        case .dictate:
            drawSymbol("mic", in: item.rect, pointSize: symbolSize * 0.92, color: fgColor)
        case .enter:
            drawSymbol("return.left", in: item.rect, pointSize: symbolSize * 0.95, color: fgColor)
        }
        ctx.restoreGState()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        if let base = ensureBaseImage() {
            base.draw(in: bounds)
        }
        let pressedIDs = Set(activeTouches.values)
        guard !pressedIDs.isEmpty else { return }
        for item in placed where pressedIDs.contains(item.id) && item.rect.insetBy(dx: -4, dy: -4).intersects(rect) {
            ctx.clear(item.rect.insetBy(dx: -2, dy: -2))
            drawKey(item, pressed: true, in: ctx)
        }
    }

    private func invalidateKeys(_ ids: [String]) {
        for id in ids {
            if let item = placed.first(where: { $0.id == id }) {
                setNeedsDisplay(item.rect.insetBy(dx: -4, dy: -4))
            }
        }
    }

    private func drawCentered(_ string: String, in rect: CGRect, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (string as NSString).size(withAttributes: attrs)
        let origin = CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
        (string as NSString).draw(at: origin, withAttributes: attrs)
    }

    private func drawSymbol(_ name: String, in rect: CGRect, pointSize: CGFloat, color: UIColor) {
        let key = "\(name)|\(Int((pointSize * 10).rounded()))|\(color == .black ? "b" : "w")"
        let img: UIImage
        if let cached = cachedSymbols[key] {
            img = cached
        } else {
            let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            guard let fresh = UIImage(systemName: name, withConfiguration: cfg)?.withTintColor(color, renderingMode: .alwaysOriginal) else { return }
            cachedSymbols[key] = fresh
            img = fresh
        }
        let s = img.size
        img.draw(in: CGRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height))
    }

    private func key(at point: CGPoint) -> PlacedKey? {
        if let exact = placed.first(where: { $0.rect.contains(point) }) { return exact }
        // Generous forgiving hit area across inter-key gaps, matching native iOS touch snapping.
        var best: (PlacedKey, CGFloat)?
        for item in placed {
            let expanded = item.rect.insetBy(dx: -10, dy: -10)
            guard expanded.contains(point) else { continue }
            let d = hypot(point.x - item.rect.midX, point.y - item.rect.midY)
            if best == nil || d < best!.1 { best = (item, d) }
        }
        return best?.0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let prevKey = baseCacheKey()
        var dirtyIDs: [String] = []
        for touch in touches {
            guard let item = key(at: touch.location(in: self)) else { continue }
            activeTouches[touch] = item.id
            dirtyIDs.append(item.id)
            haptic.impactOccurred(intensity: 0.65)
            haptic.prepare()

            switch item.kind {
            case .shift:
                shiftHeld = true
                shiftUsedWhileHeld = false
            case .switchPage(_, let target):
                page = target
                shiftHeld = false
                shiftSticky = false
                rebuildLayout()
            case .dictate:
                onDictate()
            case .letter, .symbol, .backspace, .tab, .space, .enter:
                if shiftHeld { shiftUsedWhileHeld = true }
                fire(item)
                if isRepeatable(item) { startAutoRepeat(for: item) }
            }
        }
        if baseCacheKey() != prevKey {
            setNeedsDisplay()
        } else {
            invalidateKeys(dirtyIDs)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, cancelled: Bool) {
        let prevKey = baseCacheKey()
        var dirtyIDs: [String] = []
        for touch in touches {
            guard let keyID = activeTouches.removeValue(forKey: touch) else { continue }
            dirtyIDs.append(keyID)
            if repeatingKeyID == keyID { stopAutoRepeat() }
            if keyID == "Shift" {
                shiftHeld = false
                if !cancelled && !shiftUsedWhileHeld {
                    let now = Date()
                    if capsLock {
                        capsLock = false
                        shiftSticky = false
                        lastShiftTapAt = .distantPast
                    } else if now.timeIntervalSince(lastShiftTapAt) < 0.34 {
                        capsLock = true
                        shiftSticky = false
                        lastShiftTapAt = .distantPast
                    } else {
                        shiftSticky.toggle()
                        lastShiftTapAt = now
                    }
                }
                shiftUsedWhileHeld = false
            }
        }
        if baseCacheKey() != prevKey {
            setNeedsDisplay()
        } else {
            invalidateKeys(dirtyIDs)
        }
    }

    private func isRepeatable(_ item: PlacedKey) -> Bool {
        switch item.kind {
        case .backspace, .space: return true
        default: return false
        }
    }

    private func startAutoRepeat(for item: PlacedKey) {
        stopAutoRepeat()
        repeatingKeyID = item.id
        repeatDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.repeatingKeyID == item.id else { return }
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.repeatingKeyID == item.id else { return }
                        self.fire(item)
                    }
                }
            }
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopAutoRepeat() }
    }

    deinit {
        repeatDelayTimer?.invalidate()
        repeatTimer?.invalidate()
    }

    func stopAutoRepeat() {
        repeatDelayTimer?.invalidate()
        repeatDelayTimer = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatingKeyID = nil
    }

    private func fire(_ item: PlacedKey) {
        switch item.kind {
        case .letter(let ch, let vk):
            let upper = isUppercase
            let out = upper ? ch.uppercased() : ch
            onKey(DeckKeyEvent(key: out, code: "Key\(ch.uppercased())", vk: vk, text: out, modifiers: upper ? 8 : 0))
            if shiftSticky {
                shiftSticky = false
                setNeedsDisplay()
            }

        case .symbol(let ch, let code, let vk):
            onKey(DeckKeyEvent(key: ch, code: code, vk: vk, text: ch, modifiers: 0))

        case .backspace:
            onKey(DeckKeyEvent(key: "Backspace", code: "Backspace", vk: 8, text: nil, modifiers: 0))

        case .tab:
            onKey(DeckKeyEvent(key: "Tab", code: "Tab", vk: 9, text: nil, modifiers: 0))

        case .space:
            onKey(DeckKeyEvent(key: " ", code: "Space", vk: 32, text: " ", modifiers: 0))
            if page != .letters {
                page = .letters
                rebuildLayout()
                setNeedsDisplay()
            }

        case .enter:
            onKey(DeckKeyEvent(key: "Enter", code: "Enter", vk: 13, text: "\r", modifiers: 0))

        case .shift, .switchPage, .dictate:
            break
        }
    }
}

// MARK: - Multi-Touch Glass Trackpad

struct BrowserTrackpadView: UIViewRepresentable {
    let enabled: Bool
    let showHint: Bool
    let isHoldingLeft: Bool
    let onMove: (CGSize) -> Void
    let onTouchDown: () -> Void
    let onTap: (Int) -> Void
    let onRightClick: () -> Void
    let onScroll: (CGSize) -> Void
    let onLeftButtonChanged: (Bool) -> Void

    func makeUIView(context: Context) -> TrackpadSurfaceView {
        let view = TrackpadSurfaceView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: TrackpadSurfaceView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: TrackpadSurfaceView) {
        view.onMove = onMove
        view.onTouchDown = onTouchDown
        view.onTap = onTap
        view.onRightClick = onRightClick
        view.onScroll = onScroll
        view.onLeftButtonChanged = onLeftButtonChanged
        view.isUserInteractionEnabled = enabled
        view.alpha = enabled ? 1.0 : 0.45
        view.updateAppearance(showHint: showHint, isHoldingLeft: isHoldingLeft)
    }
}

final class TrackpadSurfaceView: UIView {
    var onMove: (CGSize) -> Void = { _ in }
    var onTouchDown: () -> Void = {}
    var onTap: (Int) -> Void = { _ in }
    var onRightClick: () -> Void = {}
    var onScroll: (CGSize) -> Void = { _ in }
    var onLeftButtonChanged: (Bool) -> Void = { _ in }

    private let clickBarHeight: CGFloat = 30
    private let hintLabel = UILabel()
    private let dividerLine = UIView()
    private let clickSplitLine = UIView()
    private let leftClickLabel = UILabel()
    private let rightClickLabel = UILabel()
    private let leftZoneHighlight = UIView()
    private let rightZoneHighlight = UIView()

    // Multi-touch state: click-bar touches are tracked separately from pad touches so you can hold
    // Left Click with one thumb while dragging on the trackpad with another finger.
    private var padTouches: [UITouch: CGPoint] = [:]
    private var padStartTime = Date.distantPast
    private var padMaxTouchCount = 0
    private var padTotalMovement: CGFloat = 0
    /// How far the fingers have got from where they landed (not the length of their path, which a
    /// finger's jitter alone runs up).
    private var padOffset = CGSize.zero
    private var padFarthest: CGFloat = 0
    private var lastSingleTapAt = Date.distantPast
    private var pendingTapAndDrag = false
    private var tapAndDragActive = false

    private var leftButtonTouch: UITouch?
    private var rightButtonTouch: UITouch?

    private let haptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(white: 0.135, alpha: 1)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.11).cgColor
        clipsToBounds = true
        haptic.prepare()

        hintLabel.text = "Trackpad · Tap to click · 2-finger scroll & right-click"
        hintLabel.font = .systemFont(ofSize: 12, weight: .medium)
        hintLabel.textColor = UIColor.white.withAlphaComponent(0.28)
        hintLabel.textAlignment = .center
        hintLabel.isUserInteractionEnabled = false
        addSubview(hintLabel)

        leftZoneHighlight.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.24)
        leftZoneHighlight.alpha = 0
        leftZoneHighlight.isUserInteractionEnabled = false
        addSubview(leftZoneHighlight)

        rightZoneHighlight.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        rightZoneHighlight.alpha = 0
        rightZoneHighlight.isUserInteractionEnabled = false
        addSubview(rightZoneHighlight)

        dividerLine.backgroundColor = UIColor.white.withAlphaComponent(0.09)
        dividerLine.isUserInteractionEnabled = false
        addSubview(dividerLine)

        clickSplitLine.backgroundColor = UIColor.white.withAlphaComponent(0.09)
        clickSplitLine.isUserInteractionEnabled = false
        addSubview(clickSplitLine)

        leftClickLabel.text = "Click / Hold to Drag"
        leftClickLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        leftClickLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        leftClickLabel.textAlignment = .center
        leftClickLabel.isUserInteractionEnabled = false
        addSubview(leftClickLabel)

        rightClickLabel.text = "Right Click"
        rightClickLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        rightClickLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        rightClickLabel.textAlignment = .center
        rightClickLabel.isUserInteractionEnabled = false
        addSubview(rightClickLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func updateAppearance(showHint: Bool, isHoldingLeft: Bool) {
        hintLabel.isHidden = !showHint
        leftZoneHighlight.alpha = (isHoldingLeft || leftButtonTouch != nil) ? 1 : 0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let padH = max(40, bounds.height - clickBarHeight)
        let splitX = bounds.width * 0.62

        hintLabel.frame = CGRect(x: 16, y: (padH - 20) / 2, width: bounds.width - 32, height: 20)
        dividerLine.frame = CGRect(x: 0, y: padH, width: bounds.width, height: 1)
        clickSplitLine.frame = CGRect(x: splitX, y: padH + 6, width: 1, height: clickBarHeight - 12)
        leftZoneHighlight.frame = CGRect(x: 0, y: padH, width: splitX, height: clickBarHeight)
        rightZoneHighlight.frame = CGRect(x: splitX, y: padH, width: bounds.width - splitX, height: clickBarHeight)
        leftClickLabel.frame = leftZoneHighlight.frame
        rightClickLabel.frame = rightZoneHighlight.frame
    }

    private func isInClickBar(_ point: CGPoint) -> Bool {
        point.y >= bounds.height - clickBarHeight
    }

    private func isRightClickZone(_ point: CGPoint) -> Bool {
        point.x >= bounds.width * 0.62
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let loc = touch.location(in: self)
            if isInClickBar(loc) {
                if isRightClickZone(loc) {
                    if rightButtonTouch == nil {
                        rightButtonTouch = touch
                        rightZoneHighlight.alpha = 1
                        haptic.impactOccurred(intensity: 0.7)
                    }
                } else {
                    if leftButtonTouch == nil {
                        leftButtonTouch = touch
                        leftZoneHighlight.alpha = 1
                        haptic.impactOccurred(intensity: 0.7)
                        onLeftButtonChanged(true)
                    }
                }
                continue
            }

            if padTouches.isEmpty {
                padStartTime = Date()
                padMaxTouchCount = 0
                padTotalMovement = 0
                padOffset = .zero
                padFarthest = 0
                onTouchDown()
                // Quick second touch: becomes click-and-drag if moved, or clean double-click if lifted.
                pendingTapAndDrag = Date().timeIntervalSince(lastSingleTapAt) < 0.30
            }
            padTouches[touch] = loc
            padMaxTouchCount = max(padMaxTouchCount, padTouches.count)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var movedPadTouches: [UITouch] = []
        for touch in touches where padTouches[touch] != nil {
            movedPadTouches.append(touch)
        }
        guard !movedPadTouches.isEmpty else { return }

        var sumDX: CGFloat = 0
        var sumDY: CGFloat = 0
        for touch in movedPadTouches {
            let prev = padTouches[touch] ?? touch.previousLocation(in: self)
            let curr = touch.location(in: self)
            sumDX += curr.x - prev.x
            sumDY += curr.y - prev.y
            padTouches[touch] = curr
        }
        let avgDX = sumDX / CGFloat(movedPadTouches.count)
        let avgDY = sumDY / CGFloat(movedPadTouches.count)
        padTotalMovement += hypot(avgDX, avgDY)
        padOffset.width += avgDX
        padOffset.height += avgDY
        padFarthest = max(padFarthest, hypot(padOffset.width, padOffset.height))

        if padTouches.count >= 2 {
            // Cancel tap-and-drag if a second finger lands for scrolling.
            pendingTapAndDrag = false
            if tapAndDragActive {
                tapAndDragActive = false
                onLeftButtonChanged(false)
            }
            onScroll(CGSize(width: avgDX, height: avgDY))
        } else {
            if pendingTapAndDrag, padTotalMovement >= 8 {
                pendingTapAndDrag = false
                tapAndDragActive = true
                onLeftButtonChanged(true)
            }
            onMove(CGSize(width: avgDX, height: avgDY))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches {
            if touch == leftButtonTouch {
                leftButtonTouch = nil
                leftZoneHighlight.alpha = 0
                onLeftButtonChanged(false)
                continue
            }
            if touch == rightButtonTouch {
                rightButtonTouch = nil
                rightZoneHighlight.alpha = 0
                if !cancelled { onRightClick() }
                continue
            }
            if padTouches.removeValue(forKey: touch) != nil, padTouches.isEmpty {
                let elapsed = Date().timeIntervalSince(padStartTime)
                let wasPendingDouble = pendingTapAndDrag
                pendingTapAndDrag = false
                if tapAndDragActive {
                    tapAndDragActive = false
                    onLeftButtonChanged(false)
                } else if !cancelled && padFarthest < 14 && elapsed < 0.35 {
                    haptic.impactOccurred(intensity: 0.65)
                    if padMaxTouchCount >= 2 {
                        onRightClick()
                    } else if wasPendingDouble {
                        lastSingleTapAt = .distantPast
                        onTap(2)
                    } else {
                        lastSingleTapAt = Date()
                        onTap(1)
                    }
                }
            }
        }
    }
}
