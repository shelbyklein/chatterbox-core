#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import SwiftUI

/// Markdown renderer for replies: headings, paragraphs, bulleted and numbered lists,
/// tables, quotes, rules, and fenced code, with inline bold, italics, code, and links.
struct MarkdownText: View {
    let text: String
    /// Streaming replies grow on every chunk: skip caching transient prefixes so they don't evict finished replies.
    var isStreaming = false
    @Environment(\.readerStyle) private var style
    @Environment(\.chatFolder) private var folder

    var body: some View {
        let paths = PathLinks.context(for: text, folder: folder, cached: !isStreaming)
        let parsed = isStreaming ? Self.streamingBlocks(text) : Self.blocks(text, cached: true)
        let draftIndices = Self.draftIndices(for: parsed)
        let lastOffset = parsed.count - 1
        VStack(alignment: .leading, spacing: style.paragraphSpacing) {
            ForEach(Array(parsed.enumerated()), id: \.offset) { offset, block in
                BlockView(block: block, paths: paths, draftIndex: draftIndices[offset] ?? 0,
                          isStreaming: isStreaming && offset == lastOffset)
            }
        }
    }

    private static func draftIndices(for blocks: [Block]) -> [Int: Int] {
        var map: [Int: Int] = [:]
        var next = 0
        for (offset, block) in blocks.enumerated() {
            if case .code(_, let language, _) = block, DraftCard.languages.contains(language.lowercased()) {
                map[offset] = next
                next += 1
            }
        }
        return map
    }

    // MARK: - Blocks

    enum Block {
        case heading(level: Int, text: String)
        case paragraph(String)
        case list(items: [ListItem])
        case table(header: [String], rows: [[String]], alignments: [HorizontalAlignment])
        case quote(String)
        case rule
        /// `closed` is false while the fence is still streaming.
        case code(String, language: String, closed: Bool)
    }

    struct ListItem {
        var marker: String      // "•" or "3."
        var depth: Int
        var text: String
    }

    /// Parsed blocks of finished messages are kept, so a chat switch or re-render doesn't
    /// parse them again. A streaming message is a new text each time it grows; the cache
    /// is bounded, so those just age out.
    private final class Cached<Value>: NSObject {
        let value: Value
        init(_ value: Value) { self.value = value }
    }
    private static let blockCache: NSCache<NSString, Cached<[Block]>> = {
        let cache = NSCache<NSString, Cached<[Block]>>()
        cache.countLimit = 300
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    /// Separate small cache for completed leading paragraphs of an actively streaming reply,
    /// so incremental streaming stays O(tail) without evicting finished replies from `blockCache`.
    private static let streamingPrefixCache: NSCache<NSString, Cached<[Block]>> = {
        let cache = NSCache<NSString, Cached<[Block]>>()
        cache.countLimit = 16
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    static func blocks(_ text: String, cached: Bool = true) -> [Block] {
        guard cached else { return parseBlocks(text) }
        let key = text as NSString
        if let hit = blockCache.object(forKey: key) { return hit.value }
        let parsed = parseBlocks(text)
        blockCache.setObject(Cached(parsed), forKey: key, cost: max(text.utf8.count, 1))
        return parsed
    }

    /// Splits a streaming reply at the last blank line outside any fenced code block so completed
    /// leading blocks are parsed once and cached while only the trailing active block reparses.
    static func streamingBlocks(_ text: String) -> [Block] {
        var inFence = false
        var splitIndex: String.Index?
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[lineStart..<lineEnd]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
            } else if !inFence, trimmed.isEmpty, lineEnd < text.endIndex {
                splitIndex = text.index(after: lineEnd)
            }
            lineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
        }
        guard let splitIndex, splitIndex > text.startIndex, splitIndex < text.endIndex else {
            return parseBlocks(text)
        }
        let prefix = String(text[..<splitIndex])
        let tail = String(text[splitIndex...])
        let key = prefix as NSString
        let leading: [Block]
        if let hit = streamingPrefixCache.object(forKey: key) {
            leading = hit.value
        } else {
            leading = parseBlocks(prefix)
            streamingPrefixCache.setObject(Cached(leading), forKey: key, cost: max(prefix.utf8.count, 1))
        }
        return leading + parseBlocks(tail)
    }

    /// The uncached parse behind `blocks`.
    static func parseBlocks(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var list: [ListItem] = []
        var quote: [String] = []
        let lines = text.components(separatedBy: "\n")
        var index = 0

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
            if !list.isEmpty { blocks.append(.list(items: list)); list = [] }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))); quote = [] }
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code; an unterminated fence is still streaming, so show it anyway.
            if trimmed.hasPrefix("```") {
                flush()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                blocks.append(.code(code.joined(separator: "\n"), language: language, closed: index < lines.count))
                index += 1
                continue
            }

            if trimmed.isEmpty { flush(); index += 1; continue }

            let first = trimmed.first
            if first == "#", let match = trimmed.firstMatch(of: #/^(#{1,6})\s+(.+?)\s*#*$/#) {
                flush()
                blocks.append(.heading(level: match.1.count, text: String(match.2)))
                index += 1
                continue
            }

            if (first == "-" || first == "*" || first == "_"), trimmed.firstMatch(of: #/^([-*_])(\s*\1){2,}$/#) != nil {
                flush()
                blocks.append(.rule)
                index += 1
                continue
            }

            // A table is a pipe row followed by a separator row like |---|:--:|.
            if trimmed.hasPrefix("|") || trimmed.contains(" | "), index + 1 < lines.count,
               let alignments = tableAlignments(lines[index + 1]) {
                flush()
                let header = tableCells(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let row = lines[index].trimmingCharacters(in: .whitespaces)
                    guard row.contains("|"), !row.isEmpty else { break }
                    rows.append(tableCells(row))
                    index += 1
                }
                let width = max(header.count, rows.map(\.count).max() ?? 0)
                let pad = { (cells: [String]) in cells + Array(repeating: "", count: max(0, width - cells.count)) }
                blocks.append(.table(header: pad(header), rows: rows.map(pad),
                                     alignments: alignments + Array(repeating: .leading, count: max(0, width - alignments.count))))
                continue
            }

            if first == ">" {
                if !paragraph.isEmpty || !list.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                index += 1
                continue
            }

            let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            if (first == "-" || first == "*" || first == "+" || first == "•"), let match = trimmed.firstMatch(of: #/^[-*+•]\s+(.*)$/#) {
                if !paragraph.isEmpty || !quote.isEmpty { flush() }
                list.append(ListItem(marker: "\u{2022}", depth: indent / 2, text: String(match.1)))
                index += 1
                continue
            }
            if let first, first.isASCII, first.isNumber, let match = trimmed.firstMatch(of: #/^(\d{1,3})[.)]\s+(.*)$/#) {
                if !paragraph.isEmpty || !quote.isEmpty { flush() }
                list.append(ListItem(marker: "\(match.1).", depth: indent / 2, text: String(match.2)))
                index += 1
                continue
            }

            // A wrapped continuation of the previous list item.
            if !list.isEmpty, indent >= 2 {
                list[list.count - 1].text += " " + trimmed
                index += 1
                continue
            }
            if !list.isEmpty || !quote.isEmpty { flush() }
            paragraph.append(line)
            index += 1
        }
        flush()
        return blocks
    }

    static func tableCells(_ row: String) -> [String] {
        var body = row.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        // Split on pipes that aren't escaped (\|) or inside inline code.
        var cells: [String] = []
        var current = ""
        var inCode = false
        var previous: Character = " "
        for char in body {
            if char == "`" { inCode.toggle() }
            if char == "|", !inCode, previous != "\\" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(char)
            }
            previous = char
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells.map { $0.replacingOccurrences(of: "\\|", with: "|") }
    }

    /// The column alignments if `line` is a table separator row, else nil.
    static func tableAlignments(_ line: String) -> [HorizontalAlignment]? {
        let cells = tableCells(line)
        guard !cells.isEmpty, line.contains("-"),
              cells.allSatisfy({ $0.firstMatch(of: #/^:?-{1,}:?$/#) != nil }) else { return nil }
        return cells.map { cell in
            switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
            case (true, true): return .center
            case (false, true): return .trailing
            default: return .leading
            }
        }
    }

    // MARK: - Inline

    /// Bold, italics, links, and code spans. Code gets a subtle chip; code naming a file or
    /// folder that exists links to it in Finder (see PathLinks).
    static func inline(_ text: String, style: ReaderStyle = .defaults, paths: PathLinks? = nil) -> AttributedString {
        inline(text, style: style, paths: paths, cached: true)
    }

    private static let inlineCache: NSCache<NSString, Cached<AttributedString>> = {
        let cache = NSCache<NSString, Cached<AttributedString>>()
        cache.countLimit = 2000
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private final class TimedInline: NSObject {
        let value: AttributedString
        let at: TimeInterval
        init(_ value: AttributedString, at: TimeInterval) { self.value = value; self.at = at }
    }

    /// Short-lived (3s, matching `FileProbe.ttl`) cache of final styled + path-linked inline runs,
    /// eliminating repeated `AttributedString.runs` walks and `paths.url(for:)` checks on warm renders.
    private static let styledInlineCache: NSCache<NSString, TimedInline> = {
        let cache = NSCache<NSString, TimedInline>()
        cache.countLimit = 2000
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    /// The markdown parse of an inline run, before styling and path links (both of which
    /// depend on the reader style and the disk, so they're applied fresh each time).
    private static func parsedInline(_ text: String, cached: Bool) -> AttributedString {
        let key = text as NSString
        if cached, let hit = inlineCache.object(forKey: key) { return hit.value }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let parsed = (try? AttributedString(markdown: angleBracketPaths(text), options: options)) ?? AttributedString(text)
        if cached { inlineCache.setObject(Cached(parsed), forKey: key, cost: max(text.utf8.count, 1)) }
        return parsed
    }

    private static let angleBracketRegex = try? NSRegularExpression(pattern: #"(\]\()((?:/|~/)[^)<>\n]*\s[^)<>\n]*)(\))"#)

    /// `[name](/a path/with spaces.pdf)`: Markdown ends a link at its first space, so agents'
    /// links to such files showed as raw text. Wrapped in <…>, which Markdown allows.
    static func angleBracketPaths(_ text: String) -> String {
        guard text.contains("]("), let regex = angleBracketRegex else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1<$2>$3")
    }

    static func inline(_ text: String, style: ReaderStyle, paths: PathLinks?, cached: Bool) -> AttributedString {
        let styledKey: NSString?
        let now: TimeInterval
        if cached {
            let basesKey = paths?.bases.joined(separator: "\u{1F}") ?? ""
            let key = "\(style.textSize)|\(style.codeSize)|\(basesKey)\u{1E}\(text)" as NSString
            now = ProcessInfo.processInfo.systemUptime
            if let hit = styledInlineCache.object(forKey: key), now - hit.at < 3 {
                return hit.value
            }
            styledKey = key
        } else {
            styledKey = nil
            now = 0
        }
        var result = parsedInline(text, cached: cached)
        for run in result.runs {
            // A link to a file on this Mac (`[name](/path)`) opens like a path in code does:
            // beside the chat for PDFs and images, else shown in Finder.
            if let link = run.link, link.scheme == nil || link.scheme == "file" {
                let path = (link.scheme == "file" ? link.path : (link.absoluteString.removingPercentEncoding ?? link.absoluteString))
                if let paths, let url = paths.url(for: path) { result[run.range].link = url }
                else if path.hasPrefix("/") || path.hasPrefix("~") { result[run.range].link = PathLinks(bases: []).url(for: path) ?? link }
            }
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                result[run.range].font = style.code
                result[run.range].backgroundColor = Color.primary.opacity(0.09)
            }
            // A standalone path may be plain or bold, rather than a code span.
            // Resolve it on disk before making it clickable, and preserve explicit links.
            if run.link == nil, let paths, let url = paths.url(for: String(result[run.range].characters)) {
                result[run.range].link = url
                result[run.range].foregroundColor = Color.highlight
                result[run.range].underlineStyle = run.inlinePresentationIntent?.contains(.code) == true
                    ? Text.LineStyle(pattern: .dot) : .single
            } else if run.link != nil {
                result[run.range].foregroundColor = Color.highlight
                result[run.range].underlineStyle = .single
            }
        }
        if let styledKey {
            styledInlineCache.setObject(TimedInline(result, at: now), forKey: styledKey, cost: max(text.utf8.count, 1))
        }
        return result
    }
}

/// Render one parsed block with the same typography and link context as a whole reply.
/// Mobile conversation bubbles use this to preserve lists, tables and fenced previews.
struct MarkdownBlockText: View {
    let block: MarkdownText.Block
    let source: String
    /// Precomputed context from the enclosing reply so multi-block messages don't rescan `source` per block.
    var paths: PathLinks? = nil
    @Environment(\.chatFolder) private var folder

    var body: some View {
        BlockView(block: block, paths: paths ?? PathLinks.context(for: source, folder: folder))
    }
}

// MARK: - Views

private struct BlockView: View {
    let block: MarkdownText.Block
    let paths: PathLinks
    var draftIndex: Int = 0
    var isStreaming: Bool = false
    @Environment(\.readerStyle) private var style

    private func inline(_ text: String) -> AttributedString {
        MarkdownText.inline(text, style: style, paths: paths, cached: !isStreaming)
    }

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(inline(text))
                .font(style.heading(level))
                .padding(.top, level <= 2 ? style.paragraphSpacing * 0.6 : 2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

        case .paragraph(let text):
            Text(inline(text))
                .font(style.body)
                .lineSpacing(style.lineSpacing)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

        case .list(let items):
            VStack(alignment: .leading, spacing: max(3, style.paragraphSpacing / 2)) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(item.marker)
                            .font(style.body)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(minWidth: item.marker == "\u{2022}" ? 10 : 20, alignment: .trailing)
                        Text(inline(item.text))
                            .font(style.body)
                            .lineSpacing(style.lineSpacing)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 18)
                }
            }

        case .table(let header, let rows, let alignments):
            TableView(header: header, rows: rows, alignments: alignments, paths: paths, isStreaming: isStreaming)

        case .quote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(.tertiary).frame(width: 3)
                Text(inline(text))
                    .font(style.body)
                    .foregroundStyle(.secondary)
                    .lineSpacing(style.lineSpacing)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .rule:
            Divider().padding(.vertical, 4)

        case .code(let code, let language, let closed):
            if DraftCard.languages.contains(language.lowercased()) {
                DraftCard(draft: code, closed: closed, draftIndex: draftIndex)
            } else if A2UIParser.languages.contains(language.lowercased()),
                      let surface = A2UIParser.parse(code, closed: closed).primarySurface {
                A2UISurfaceView(source: code, surface: surface, closed: closed, paths: paths)
            } else if ReplyActions.languages.contains(language.lowercased()), !ReplyActions.parse(code).isEmpty {
                ActionButtons(actions: ReplyActions.parse(code), closed: closed)
            } else {
                CodeBlock(code: code, language: language, closed: closed)
            }
        }
    }
}

private struct TableView: View {
    let header: [String]
    let rows: [[String]]
    let alignments: [HorizontalAlignment]
    let paths: PathLinks
    var isStreaming: Bool = false
    @Environment(\.readerStyle) private var style

    #if os(iOS)
    @State private var viewport: CGFloat = 0
    #endif

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            table
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport = $0 }
        #endif
    }

    @ViewBuilder private var table: some View {
        #if os(iOS)
        MobileTableLayout(columns: header.count, viewport: viewport, minimum: 20 + 5 * style.textSize) {
            ForEach(header.indices, id: \.self) { column in
                mobileCell(header[column], column: column, row: -1)
                    .fontWeight(.semibold)
            }
            ForEach(rows.indices, id: \.self) { row in
                ForEach(header.indices, id: \.self) { column in
                    mobileCell(rows[row][column], column: column, row: row)
                }
            }
        }
        #else
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(header.indices, id: \.self) { column in
                    cell(header[column], column: column).fontWeight(.semibold)
                }
            }
            .background(Color.primary.opacity(0.06))
            ForEach(rows.indices, id: \.self) { row in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(header.indices, id: \.self) { column in
                        cell(rows[row][column], column: column)
                    }
                }
                .background(row.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.025))
            }
        }
        #endif
    }

    #if os(iOS)
    private func mobileCell(_ text: String, column: Int, row: Int) -> some View {
        let alignment = alignments[column]
        let value = MarkdownText.inline(text, style: style, paths: paths, cached: !isStreaming)
        let compactNumber = value.characters.count <= 20 && value.characters.contains(where: \.isNumber)
            && !value.characters.contains(where: \.isWhitespace)
        return Text(value)
            .font(style.secondary)
            .lineSpacing(style.lineSpacing * 0.6)
            .multilineTextAlignment(alignment == .trailing ? .trailing : alignment == .center ? .center : .leading)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(row < 0 ? 0.06 : row.isMultiple(of: 2) ? 0 : 0.025))
            .overlay(alignment: .top) { if row >= 0 { Divider() } }
            .layoutValue(key: TableNumber.self, value: compactNumber)
    }
    #else
    private func cell(_ text: String, column: Int) -> some View {
        let alignment = alignments[column]
        // Measured at the width it wraps to: inside the sideways scroll view a cell gets no
        // width, and plain text would report a one-line height, so wrapped lines spilled
        // over the rows below.
        return WrappingWidth(maxWidth: 360) {
            Text(MarkdownText.inline(text, style: style, paths: paths, cached: !isStreaming))
                .font(style.secondary)
                .lineSpacing(style.lineSpacing * 0.6)
                .multilineTextAlignment(alignment == .trailing ? .trailing : alignment == .center ? .center : .leading)
                .textSelection(.enabled)
        }
            // Fills its column, so the row's shading reaches across every cell.
            .frame(minWidth: 40, maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .gridColumnAlignment(alignment)
    }
    #endif
}

#if os(iOS)
private struct TableNumber: LayoutValueKey {
    static let defaultValue = false
}

/// A horizontal ScrollView proposes unlimited width. Share its actual viewport
/// across columns, reserving room for short numbers before wrapping prose.
private struct MobileTableLayout: Layout {
    let columns: Int
    let viewport: CGFloat
    let minimum: CGFloat

    struct Metrics {
        var widths: [CGFloat]
        var heights: [CGFloat]
    }

    func makeCache(subviews: Subviews) -> Metrics {
        Metrics(widths: [], heights: [])
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics) -> CGSize {
        guard columns > 0 else { return .zero }
        var widths = Array(repeating: CGFloat(60), count: columns)
        var ideal = widths
        for (index, cell) in subviews.enumerated() {
            let column = index % columns
            let natural = min(380, ceil(cell.sizeThatFits(.unspecified).width))
            ideal[column] = max(ideal[column], natural)
            widths[column] = max(widths[column], cell[TableNumber.self] ? natural : min(natural, minimum))
        }
        // Only compress when the whole table can fit. For wider tables keep
        // their natural column widths and scroll rather than making tall rows.
        var spare = viewport - widths.reduce(0, +)
        if spare < 0 || ideal.reduce(0, +) <= viewport {
            widths = ideal
        } else {
            let order = widths.indices.sorted { ideal[$0] - widths[$0] < ideal[$1] - widths[$1] }
            for (offset, column) in order.enumerated() {
                let extra = min(ideal[column] - widths[column], spare / CGFloat(columns - offset))
                widths[column] += extra
                spare -= extra
            }
        }
        var heights = Array(repeating: CGFloat.zero, count: (subviews.count + columns - 1) / columns)
        for (index, cell) in subviews.enumerated() {
            let size = cell.sizeThatFits(.init(width: widths[index % columns], height: nil))
            heights[index / columns] = max(heights[index / columns], ceil(size.height))
        }
        cache = Metrics(widths: widths, heights: heights)
        return CGSize(width: widths.reduce(0, +), height: heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics) {
        guard columns > 0 else { return }
        var point = bounds.origin
        for (index, cell) in subviews.enumerated() {
            let column = index % columns
            let height = cache.heights[index / columns]
            let width = cache.widths[column]
            cell.place(at: point, proposal: .init(width: width, height: height))
            point.x += width
            if column == columns - 1 {
                point.x = bounds.minX
                point.y += height
            }
        }
    }
}
#endif

/// Lays text out no wider than `maxWidth`, and reports the height it takes at that width,
/// even when the parent offers no width (as a sideways scroll view doesn't).
private struct WrappingWidth: Layout {
    var maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(.unspecified).width
        let width = min(proposal.width ?? ideal, ideal, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = min(bounds.width, maxWidth)
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: width, height: nil))
    }
}

#if canImport(AppKit)
private struct RunInTerminalKey: EnvironmentKey { static let defaultValue: ((String) -> Void)? = nil }
extension EnvironmentValues {
    /// Set by a chat: types a shell command into its terminal panel.
    var runInTerminal: ((String) -> Void)? {
        get { self[RunInTerminalKey.self] }
        set { self[RunInTerminalKey.self] = newValue }
    }
}
#endif

/// One-tap next steps an agent offers under its reply, from an ```actions block: one per line,
/// `Label | the message it sends` (just `ship` is both). A button only sends its message into
/// the same thread, as if Shelby typed it, except an Agent Browser link (BrowserLink:
/// `chatterbox://browser`, with a tab or a page after it or not), which opens there directly
/// without sending a chat message.
struct ReplyAction: Hashable {
    var label: String
    var message: String

    /// The tab or page it opens in Agent Browser, for a button that does that.
    var browserLink: BrowserLink? { BrowserLink(message) }
}

enum ReplyActions {
    static let languages: Set<String> = ["actions"]
    /// More than this is a menu, not a next step.
    static let limit = 5

    static func containsInteractiveBlock(_ text: String) -> Bool {
        text.contains("```actions") || text.contains("```a2ui")
    }

    static func parse(_ block: String) -> [ReplyAction] {
        var actions: [ReplyAction] = []
        for raw in block.components(separatedBy: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            // "- Ship | ship" reads as a list too.
            if line.hasPrefix("- ") || line.hasPrefix("* ") { line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            guard !line.isEmpty else { continue }
            let parts = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            let label = String((parts.first ?? "").prefix(60))
            let message = parts.count > 1 && !parts[1].isEmpty ? parts[1] : label
            guard !label.isEmpty, !message.isEmpty else { continue }
            // A cut link would open the wrong page.
            let whole = BrowserLink(message) != nil
            actions.append(ReplyAction(label: label, message: whole ? message : String(message.prefix(2_000))))
            if actions.count == limit { break }
        }
        return actions
    }

    /// Where a reply's buttons stand: live while it's the newest reply and nothing was sent
    /// after it; used once a message followed (the one it sent, if a button sent it); stale
    /// once another reply came.
    enum State: Equatable {
        case live
        case used(String?)
        case stale
    }

    /// What follows a reply in the thread, as far as its buttons care.
    enum Turn {
        case user(String)
        case reply
        case other
    }

    static func state<S: Sequence>(following turns: S) -> State where S.Element == Turn {
        for turn in turns {
            switch turn {
            case .user(let text): return .used(text.trimmingCharacters(in: .whitespacesAndNewlines))
            case .reply: return .stale
            case .other: continue
            }
        }
        return .live
    }
}

/// The reply an ```actions block sits in: where its buttons stand, and how they send.
struct ReplyActionContext {
    var state: ReplyActions.State
    var send: (String) -> Void
    /// The thread's agent color (Claude's or Codex's), so the buttons read as that provider's.
    var tint: Color? = nil
    /// Copies a button's prompt text into the main composer without sending (touch-and-hold / context menu).
    var copyToPrompt: ((String) -> Void)? = nil
}

private struct ReplyActionsKey: EnvironmentKey { static let defaultValue: ReplyActionContext? = nil }
private struct OpenAgentBrowserKey: EnvironmentKey { static let defaultValue: ((BrowserLink) -> Void)? = nil }
extension EnvironmentValues {
    /// Set on a reply in a chat; without it (a document, a preview) the buttons only show.
    var replyActions: ReplyActionContext? {
        get { self[ReplyActionsKey.self] }
        set { self[ReplyActionsKey.self] = newValue }
    }
    /// Opens the embedded/remote Agent Browser directly from a reply button (`chatterbox://browser`).
    var openAgentBrowser: ((BrowserLink) -> Void)? {
        get { self[OpenAgentBrowserKey.self] }
        set { self[OpenAgentBrowserKey.self] = newValue }
    }
}

/// An ```actions block: a row of buttons. Only the newest reply's message-sending buttons are live;
/// tapping one sends its message and the row greys out, with the one used ticked. An Agent Browser
/// button (`chatterbox://browser`) opens the browser directly and stays reusable.
struct ActionButtons: View {
    let actions: [ReplyAction]
    var closed = true
    @Environment(\.replyActions) private var context
    @Environment(\.openAgentBrowser) private var openAgentBrowser
    /// Tapped here, before the sent message shows in the thread.
    @State private var tapped: String?
    /// Briefly highlighted after touch-and-hold copies a button's text into the main prompt box.
    @State private var copiedIndex: Int?
    @State private var copiedResetTask: Task<Void, Never>?

    private var state: ReplyActions.State {
        if let tapped { return .used(tapped) }
        guard closed, let context else { return .stale }
        return context.state
    }

    var body: some View {
        let state = state
        let live = state == .live
        VStack(alignment: .leading, spacing: 6) {
            ReplyActionsFlowLayout(spacing: 10) {
                buttons(state: state)
            }
            if copiedIndex != nil {
                Text("Copied to prompt").font(.caption).foregroundStyle(.secondary)
                    .transition(.opacity)
            } else if case .used(let sent) = state, let sent, actions.contains(where: { Self.same($0.message, sent) }) {
                Text("Sent").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(live ? "reply-actions-live" : "reply-actions-used")
        .onDisappear { copiedResetTask?.cancel() }
    }

    private func copyActionToPrompt(_ action: ReplyAction, index: Int) {
        guard let copyToPrompt = context?.copyToPrompt else { return }
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
        copyToPrompt(action.message)
        withAnimation(.easeOut(duration: 0.16)) { copiedIndex = index }
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { copiedIndex = nil }
        }
    }

    @ViewBuilder
    private func buttons(state: ReplyActions.State) -> some View {
        ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
            let browserLink = action.browserLink
            let isBrowser = browserLink != nil
            let active = isBrowser ? (closed && openAgentBrowser != nil) : (state == .live)
            let canCopy = !isBrowser && closed && context?.copyToPrompt != nil
            let isCopied = copiedIndex == index
            let chosen: Bool = {
                guard !isBrowser else { return false }
                if case .used(let sent) = state, let sent { return Self.same(action.message, sent) }
                return false
            }()
            Button {
                if let browserLink {
                    openAgentBrowser?(browserLink)
                    return
                }
                guard state == .live, let context else { return }
                ActiveDraftEditors.commitAll()
                tapped = action.message
                context.send(action.message)
            } label: {
                let tint = context?.tint ?? .accentColor
                let primary = active && (state == .live ? index == 0 : false)
                let pill = RoundedRectangle(cornerRadius: 19, style: .continuous)
                HStack(spacing: 6) {
                    if isBrowser {
                        Image(systemName: "globe")
                    } else if isCopied {
                        Image(systemName: "text.insert")
                    } else if chosen {
                        Image(systemName: "checkmark")
                    }
                    Text(action.label)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout.weight(index == 0 ? .semibold : .medium))
                .foregroundStyle(primary ? Color.white : active ? tint : Color.secondary)
                .padding(.horizontal, 16).padding(.vertical, 9)
                // A clear shape: the first (main) action filled with the provider's color, the
                // others outlined in it; used or stale ones go quiet.
                .background(pill.fill(primary ? tint : tint.opacity(active ? 0.14 : 0.06)))
                .overlay(pill.strokeBorder(active ? tint.opacity(primary ? 0 : 0.75) : Color.secondary.opacity(0.35), lineWidth: 1.2))
                .contentShape(pill)
            }
            .buttonStyle(.plain)
            .disabled(!active)
            .opacity(active || chosen ? 1 : 0.6)
            #if canImport(AppKit)
            .help(isBrowser ? "Opens the Agent Browser" : (state == .live ? "Click to send \u{201C}\(action.message)\u{201D} · hold or right-click to copy into prompt" : "Used, or no longer the newest reply · hold or right-click to copy into prompt"))
            #endif
            .accessibilityHint(isBrowser ? "Opens the Agent Browser" : (canCopy ? "Tap to send, or touch and hold to copy into the message box" : ""))
            .accessibilityIdentifier("reply-action-\(index)")
            .highPriorityGesture(
                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                    guard canCopy else { return }
                    copyActionToPrompt(action, index: index)
                },
                including: canCopy ? .all : .none
            )
            #if canImport(AppKit)
            .contextMenu {
                if canCopy {
                    Button { copyActionToPrompt(action, index: index) } label: {
                        Label("Copy to Prompt", systemImage: "text.insert")
                    }
                }
            }
            #endif
        }
    }

    static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines) == b.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Wrapping flow layout for reply action buttons so labels always show their full text.
private struct ReplyActionsFlowLayout: Layout {
    var spacing: CGFloat = 10

    private func measure(_ subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard maxWidth.isFinite, ideal.width > maxWidth else { return ideal }
        let wrapped = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        return CGSize(width: min(wrapped.width, maxWidth), height: wrapped.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = measure(subview, maxWidth: maxWidth)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(usedWidth, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width > 0 ? bounds.width : .infinity
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = measure(subview, maxWidth: maxWidth)
            if x > bounds.minX && x + size.width > bounds.maxX + 0.5 {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: size.width, height: size.height))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Called when the user saves an in-place edit to the Nth ```draft / ```email block in a reply.
private struct DraftEditActionKey: EnvironmentKey { static let defaultValue: ((Int, String) -> Void)? = nil }
extension EnvironmentValues {
    var onEditDraft: ((Int, String) -> Void)? {
        get { self[DraftEditActionKey.self] }
        set { self[DraftEditActionKey.self] = newValue }
    }
}

/// Tracks any open inline DraftCard editors on screen so tapping a reply action button
/// or hitting Send commits unsaved draft edits first (avoiding sending stale text).
@MainActor
enum ActiveDraftEditors {
    private static var committers: [UUID: () -> Void] = [:]

    static func register(_ id: UUID, commit: @escaping () -> Void) {
        committers[id] = commit
    }

    static func unregister(_ id: UUID) {
        committers.removeValue(forKey: id)
    }

    static func commitAll() {
        let pending = Array(committers.values)
        committers.removeAll()
        for commit in pending { commit() }
    }
}

/// Something to send or paste elsewhere (an email, a message), from a ```draft block:
/// shown as it will read, with inline Edit, Copy (formatted, for Mail and Outlook, and plain)
/// and, for an email, its subject on its own and Open in Mail.
struct DraftCard: View {
    static let languages: Set<String> = ["draft", "email"]

    /// The incoming message this draft is replying to (parsed from below a `---original---` line).
    struct OriginalMessage: Equatable {
        var from: String?
        var date: String?
        var subject: String?
        var body: String
        /// Raw text after the separator, preserved verbatim when the reply is edited in place.
        var raw: String
    }

    let draft: String
    var closed = true
    var draftIndex = 0
    @Environment(\.readerStyle) private var style
    @Environment(\.openURL) private var openURL
    @Environment(\.onEditDraft) private var onEditDraft
    @State private var copied: String?
    @State private var editorID = UUID()
    @State private var isEditing = false
    @State private var hasSubject = false
    @State private var editingSubject = ""
    @State private var editingBody = ""
    @State private var editingOriginal: String? = nil
    @State private var showOriginal = true

    nonisolated private static func isOriginalSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("---") else { return false }
        let inner = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "- \t")).lowercased()
        return inner == "original" || inner == "original message"
    }

    nonisolated private static func cleanHeaderValue(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("**"), s.hasSuffix("**"), s.count > 4 {
            s = String(s.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        return s
    }

    nonisolated private static func splitOriginal(_ text: String) -> (reply: String, original: OriginalMessage?) {
        let lines = text.components(separatedBy: "\n")
        guard let sepIndex = lines.firstIndex(where: isOriginalSeparator) else {
            return (text, nil)
        }
        let reply = lines[..<sepIndex].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawOriginal = lines[(sepIndex + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawOriginal.isEmpty else { return (reply, nil) }

        var from: String?
        var date: String?
        var subject: String?
        var bodyStart = 0
        let origLines = rawOriginal.components(separatedBy: "\n")
        while bodyStart < origLines.count {
            let line = origLines[bodyStart].trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if from != nil || date != nil || subject != nil {
                    bodyStart += 1
                    break
                }
                bodyStart += 1
                continue
            }
            let lower = line.lowercased()
            if from == nil, lower.hasPrefix("from:") {
                from = cleanHeaderValue(String(line.dropFirst("from:".count)))
                bodyStart += 1
            } else if date == nil, lower.hasPrefix("date:") {
                date = cleanHeaderValue(String(line.dropFirst("date:".count)))
                bodyStart += 1
            } else if date == nil, lower.hasPrefix("sent:") {
                date = cleanHeaderValue(String(line.dropFirst("sent:".count)))
                bodyStart += 1
            } else if subject == nil, lower.hasPrefix("subject:") {
                subject = cleanHeaderValue(String(line.dropFirst("subject:".count)))
                bodyStart += 1
            } else {
                break
            }
        }
        let body = origLines[bodyStart...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (reply, OriginalMessage(from: from, date: date, subject: subject, body: body, raw: rawOriginal))
    }

    /// Returns just the outgoing draft (subject + body), excluding any `---original---` section.
    nonisolated static func strippingOriginal(_ raw: String) -> String {
        splitOriginal(raw.trimmingCharacters(in: .whitespacesAndNewlines)).reply
    }

    /// An email's "Subject:" first line, apart from its outgoing reply body (never includes the original message).
    var parts: (subject: String?, body: String) {
        let reply = Self.splitOriginal(draft.trimmingCharacters(in: .whitespacesAndNewlines)).reply
        let lines = reply.components(separatedBy: "\n")
        guard let first = lines.first, first.lowercased().hasPrefix("subject:") else { return (nil, reply) }
        let subject = Self.plain(String(first.dropFirst("subject:".count))).trimmingCharacters(in: .whitespaces)
        return (subject, lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The incoming message this draft replies to, when present below `---original---`.
    var originalMessage: OriginalMessage? {
        Self.splitOriginal(draft.trimmingCharacters(in: .whitespacesAndNewlines)).original
    }

    private var canSave: Bool {
        !editingBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (hasSubject && !editingSubject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var editorHeight: CGFloat {
        let wrapWidth = 68
        let estimatedLines = editingBody.components(separatedBy: "\n").reduce(0) { sum, line in
            sum + max(1, (line.count + wrapWidth - 1) / wrapWidth)
        }
        #if canImport(AppKit)
        return min(max(CGFloat(estimatedLines) * 21 + 28, 150), 460)
        #else
        return min(max(CGFloat(estimatedLines) * 22 + 28, 150), 320)
        #endif
    }

    var body: some View {
        let (subject, text) = parts
        let original = originalMessage
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(
                    isEditing
                        ? (hasSubject ? "Editing email draft" : "Editing draft")
                        : (subject == nil ? "Draft" : "Email draft"),
                    systemImage: subject == nil && !hasSubject ? "doc.on.clipboard" : "envelope"
                )
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                if isEditing {
                    Button("Cancel") {
                        isEditing = false
                        ActiveDraftEditors.unregister(editorID)
                    }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        #if canImport(AppKit)
                        .keyboardShortcut(.cancelAction)
                        #endif
                        .accessibilityIdentifier("draft-cancel")
                    Button("Save") { saveEdits() }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .disabled(!canSave)
                        #if canImport(AppKit)
                        .keyboardShortcut(.return, modifiers: .command)
                        #endif
                        .accessibilityIdentifier("draft-save")
                } else if closed {
                    if onEditDraft != nil {
                        Button("Edit") { beginEditing(subject: subject, body: text, original: original?.raw) }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .lineLimit(1)
                            .accessibilityIdentifier("draft-edit")
                    }
                    if let subject, !subject.isEmpty {
                        button("Copy Subject", key: "subject") { Self.copy(plain: subject, rich: nil) }
                        button("Open in Mail", key: "mail") {
                            if let url = Self.mailURL(subject: subject, body: Self.plain(text)) { openURL(url) }
                        }
                    }
                    button("Copy", key: "body") { Self.copy(plain: Self.plain(text), rich: Self.rich(text)) }
                        .fontWeight(.semibold)
                }
            }
            if isEditing {
                if hasSubject {
                    HStack(spacing: 6) {
                        Text("Subject:").font(style.body).foregroundStyle(.secondary)
                        TextField("Subject", text: $editingSubject)
                            .textFieldStyle(.plain)
                            .font(style.body.bold())
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary))
                    Divider()
                }
                TextEditor(text: $editingBody)
                    .font(style.body)
                    .lineSpacing(style.lineSpacing)
                    .scrollContentBackground(.hidden)
                    .frame(height: editorHeight)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.45)))
                #if canImport(AppKit)
                HStack {
                    Spacer()
                    Text("\u{2318}\u{21A9} to save \u{00B7} Esc to cancel")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                #endif
                if let original {
                    originalMessageSection(original)
                }
            } else {
                if let subject {
                    (Text("Subject: ").foregroundStyle(.secondary) + Text(subject).bold())
                        .font(style.body).textSelection(.enabled)
                    Divider()
                }
                MarkdownText(text: text)
                    .environment(\.onEditDraft, nil)
                if let original {
                    originalMessageSection(original)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.35)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(isEditing ? AnyShapeStyle(Color.accentColor.opacity(0.55)) : AnyShapeStyle(.quaternary)))
        .onChange(of: isEditing) { _, editing in
            if editing { syncEditorRegistration() } else { ActiveDraftEditors.unregister(editorID) }
        }
        .onChange(of: editingSubject) { _, _ in
            if isEditing { syncEditorRegistration() }
        }
        .onChange(of: editingBody) { _, _ in
            if isEditing { syncEditorRegistration() }
        }
        .onDisappear { ActiveDraftEditors.unregister(editorID) }
    }

    @ViewBuilder
    private func originalMessageSection(_ original: OriginalMessage) -> some View {
        let meta = [original.from, original.date]
            .compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .joined(separator: " \u{00B7} ")
        VStack(alignment: .leading, spacing: 8) {
            Divider().opacity(0.6)
            Button {
                withAnimation(.smooth(duration: 0.18)) { showOriginal.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Original message")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: showOriginal ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("draft-original-toggle")

            if showOriginal {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Color.secondary.opacity(0.32))
                        .frame(width: 2.5)
                    VStack(alignment: .leading, spacing: 6) {
                        if let origSubject = original.subject, !origSubject.isEmpty {
                            Text(origSubject)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if !original.body.isEmpty {
                            MarkdownText(text: original.body)
                                .environment(\.onEditDraft, nil)
                                .opacity(0.76)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 2)
                .accessibilityIdentifier("draft-original-body")
            }
        }
    }

    private func syncEditorRegistration() {
        let commit = saveEdits
        ActiveDraftEditors.register(editorID) { commit() }
    }

    private func beginEditing(subject: String?, body: String, original: String?) {
        hasSubject = subject != nil
        editingSubject = subject ?? ""
        editingBody = body
        editingOriginal = original
        isEditing = true
        syncEditorRegistration()
    }

    private func saveEdits() {
        ActiveDraftEditors.unregister(editorID)
        guard isEditing, canSave else { return }
        let updated = Self.compose(subject: hasSubject ? editingSubject : nil, body: editingBody, original: editingOriginal)
        isEditing = false
        onEditDraft?(draftIndex, updated)
    }

    static func compose(subject: String?, body: String, original: String? = nil) -> String {
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply: String
        if let subject {
            let cleanSubject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanSubject.isEmpty {
                reply = cleanBody
            } else if cleanBody.isEmpty {
                reply = "Subject: \(cleanSubject)"
            } else {
                reply = "Subject: \(cleanSubject)\n\n\(cleanBody)"
            }
        } else {
            reply = cleanBody
        }
        if let original {
            let cleanOriginal = original.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanOriginal.isEmpty {
                return reply.isEmpty ? "---original---\n\(cleanOriginal)" : "\(reply)\n\n---original---\n\(cleanOriginal)"
            }
        }
        return reply
    }

    /// Replaces the Nth closed ```draft / ```email fenced block inside a reply's Markdown text,
    /// leaving surrounding text and any other fenced blocks untouched.
    static func replacingDraft(at targetIndex: Int, in markdown: String, with newDraft: String) -> String? {
        let lines = markdown.components(separatedBy: "\n")
        var result: [String] = []
        var index = 0
        var draftNumber = 0
        var replaced = false

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces).lowercased()
                let openLine = line
                var inner: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    inner.append(lines[index])
                    index += 1
                }
                let hasClose = index < lines.count
                let closeLine = hasClose ? lines[index] : nil
                if hasClose { index += 1 }

                if languages.contains(language) {
                    if draftNumber == targetIndex && hasClose && !replaced {
                        result.append(openLine)
                        if !newDraft.isEmpty {
                            result.append(contentsOf: newDraft.components(separatedBy: "\n"))
                        }
                        if let closeLine { result.append(closeLine) }
                        replaced = true
                    } else {
                        result.append(openLine)
                        result.append(contentsOf: inner)
                        if let closeLine { result.append(closeLine) }
                    }
                    draftNumber += 1
                } else {
                    result.append(openLine)
                    result.append(contentsOf: inner)
                    if let closeLine { result.append(closeLine) }
                }
            } else {
                result.append(line)
                index += 1
            }
        }
        return replaced ? result.joined(separator: "\n") : nil
    }

    private func button(_ title: String, key: String, action: @escaping () -> Void) -> some View {
        Button(copied == key ? "Copied" : title) {
            action()
            if key != "mail" {
                copied = key
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == key { copied = nil } }
            }
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .lineLimit(1)
        .accessibilityIdentifier("draft-" + key)
    }

    /// Bullets as "•", Markdown marks gone: what pastes into a plain text field.
    static func plain(_ markdown: String) -> String {
        bulleted(markdown).components(separatedBy: "\n").map { line in
            (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                .map { String($0.characters) } ?? line
        }.joined(separator: "\n")
    }

    /// The same with bold, italics and links kept, as RTF.
    static func rich(_ markdown: String) -> Data? {
        guard let parsed = try? NSAttributedString(markdown: Data(bulleted(markdown).utf8),
                                                    options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return nil }
        // Markdown marks bold and italics as intents; RTF needs fonts.
        let attributed = NSMutableAttributedString(attributedString: parsed)
        let whole = NSRange(location: 0, length: attributed.length)
        #if canImport(AppKit)
        typealias Font = NSFont
        func styled(_ bold: Bool, _ italic: Bool) -> Font {
            var font = Font.systemFont(ofSize: 13, weight: bold ? .semibold : .regular)
            if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            return font
        }
        #else
        typealias Font = UIFont
        func styled(_ bold: Bool, _ italic: Bool) -> Font {
            let font = Font.systemFont(ofSize: 15, weight: bold ? .semibold : .regular)
            guard italic, let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic) else { return font }
            return Font(descriptor: descriptor, size: 15)
        }
        #endif
        attributed.addAttribute(.font, value: styled(false, false), range: whole)
        attributed.enumerateAttribute(.inlinePresentationIntent, in: whole) { value, range, _ in
            guard let raw = value as? UInt else { return }
            let intent = InlinePresentationIntent(rawValue: raw)
            let bold = intent.contains(.stronglyEmphasized), italic = intent.contains(.emphasized)
            if bold || italic { attributed.addAttribute(.font, value: styled(bold, italic), range: range) }
        }
        return try? attributed.data(from: whole, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    private static func bulleted(_ markdown: String) -> String {
        markdown.components(separatedBy: "\n").map { line in
            let trimmed = line.drop { $0 == " " }
            let indent = String(repeating: "    ", count: (line.count - trimmed.count) / 2)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") { return indent + "• " + trimmed.dropFirst(2) }
            return line
        }.joined(separator: "\n")
    }

    static func copy(plain: String, rich: Data?) {
        #if canImport(AppKit)
        let board = NSPasteboard.general
        board.clearContents()
        if let rich { board.setData(rich, forType: .rtf) }
        board.setString(plain, forType: .string)
        #else
        var item: [String: Any] = ["public.utf8-plain-text": plain]
        if let rich { item["public.rtf"] = rich }
        UIPasteboard.general.items = [item]
        #endif
    }

    /// A new message in the default mail app, addressed to no one yet.
    static func mailURL(subject: String, body: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = ""
        parts.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        return parts.url
    }
}

private struct CodeBlock: View {
    let code: String
    let language: String
    var closed = true
    @Environment(\.readerStyle) private var style
    #if canImport(AppKit)
    @Environment(\.runInTerminal) private var runInTerminal
    #endif

    private var isShell: Bool {
        ["bash", "sh", "zsh", "shell", "console", "terminal", "fish"].contains(language.lowercased())
    }
    @State private var copied = false
    @State private var showCode = false

    /// HTML and SVG blocks can be previewed live (HTMLPreview on the Mac, MobileHTMLPreview on iOS).
    private var preview: PreviewSource? {
        let lang = language.lowercased()
        let head = code.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200).lowercased()
        if lang == "svg" || (lang.isEmpty || lang == "xml") && head.hasPrefix("<svg") { return .svg(code) }
        if lang == "html" || lang == "htm" || lang.isEmpty && (head.hasPrefix("<!doctype html") || head.hasPrefix("<html")) {
            return .html(code)
        }
        return nil
    }

    var body: some View {
        if let preview, closed {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Picker("", selection: $showCode) {
                        Text("Preview").tag(false)
                        Text("Code").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    copyButton
                }
                if showCode { codeBody } else { HTMLPreview(source: preview) }
            }
        } else {
            codeBody
        }
    }

    private var copyButton: some View {
        Button(copied ? "Copied" : "Copy") {
            #if canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
            #else
            UIPasteboard.general.string = code
            #endif
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        }
        .buttonStyle(.borderless)
        .font(.caption)
    }

    private var codeBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                #if canImport(AppKit)
                if isShell, closed, let runInTerminal {
                    Button("Run in Terminal") { runInTerminal(code) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("Type this into the terminal at the bottom of the chat. You press Return.")
                }
                #endif
                copyButton
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(style.code)
                    .lineSpacing(style.lineSpacing * 0.5)
                    .textSelection(.enabled)
                    .padding(12)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }
}
