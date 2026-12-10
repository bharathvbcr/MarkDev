//
//  HTMLFlow.swift
//  MarkDevKit
//
//  A constrained HTML fragment: GitHub README chrome, not a browser.
//

import CoreGraphics
import Foundation

/// A handful of HTML that GitHub READMEs actually write, drawn in place of
/// its source.
///
/// The editor is not an HTML renderer. Recognising a fragment means hiding
/// it, so this admits only the constructs a README uses to *present* a note
/// — a centred heading, a badge row, a `<details>` block, an all-contributors
/// table of linked avatars, a project table whose section rows span the grid
/// — and refuses everything else. Unknown tags, scripts, and leftover text
/// after a closer keep their source. HTML comments are hidden separately, and
/// a comment inside a table is skipped rather than drawn: GitHub draws
/// nothing for them.
///
/// The grammar of each tag is CommonMark's, via ``HTMLTagScanner``. A
/// looser reader would hide lines the core still calls text.
public struct HTMLFlow: Equatable, Sendable, Hashable {
    public enum Alignment: Equatable, Sendable {
        case leading
        case center
        case trailing
    }

    /// How a table cell sits in a row taller than it is.
    ///
    /// The browser's table row is `vertical-align: middle` unless `valign`
    /// says otherwise. Only ``HTMLFlowLayout``'s table pass reads this; a
    /// paragraph keeps the default and lays out from the top of its own line.
    public enum VerticalAlignment: Equatable, Sendable, Hashable {
        case top
        case middle
        case bottom
    }

    public struct Image: Equatable, Sendable, Hashable {
        public let source: String
        public let alt: String
        public let width: CGFloat?
        public let fillsColumn: Bool
        /// The wrapping `<a href>`, if the picture is a link.
        public let href: String?
    }

    public struct Run: Equatable, Sendable, Hashable {
        public let text: String
        public let bold: Bool
        public let italic: Bool
        public let mono: Bool
        public let href: String?
    }

    public enum Item: Equatable, Sendable, Hashable {
        case image(Image)
        case run(Run)
        case lineBreak
    }

    public let alignment: Alignment
    public let items: [Item]
    /// 1…6 when this fragment is an `<hN>`. `nil` is body text.
    public let headingLevel: Int?
    /// An HTML table of cells, each itself a fragment. `nil` is not a table.
    public let rows: [[HTMLFlow]]?
    /// How many columns a table cell occupies. `1` everywhere else.
    ///
    /// A section row in a README is one `<td colspan="3">`. Without this the
    /// cell is laid out in the first column only, and the heading it carries
    /// sits in a third of the table.
    public let columnSpan: Int
    /// A `width` on a `<td>` or `<th>`, in points. `nil` shares the remainder.
    ///
    /// The icon column of a project table is `width="72"` on the header cell.
    /// That is a statement about the column, not about the picture inside it.
    public let columnWidth: CGFloat?
    /// `valign` on a `<td>` or `<th>`. Absent is middle, matching the row.
    public let verticalAlignment: VerticalAlignment

    /// The most a fragment may measure before it is refused.
    ///
    /// An HTML *block* has no length limit, and a README can paste a page of
    /// markup. Walking that on the keystroke path has to stop somewhere; a
    /// GitHub badge row is a couple of kilobytes, and 32KB is already far
    /// past any fragment this is meant to draw.
    public static let maximumLength = 32_768

    /// A pathological row of images is still a row, but not an unbounded one.
    public static let maximumItems = 64

    /// All-contributors writes seven columns; a few extra is slack, not a grid.
    public static let maximumColumns = 12

    public static let maximumRows = 32

    /// How many HTML blocks a table split by blank lines may be stitched from.
    ///
    /// CommonMark ends an HTML block at a blank line, so a README that leaves
    /// a blank line between `<tr>`s arrives as one block per row. The row cap
    /// is the grid; a few more covers `thead`, `tbody`, and the closer.
    public static let maximumStitchedBlocks = maximumRows + 8

    public var images: [Image] {
        if let rows {
            return rows.flatMap { $0.flatMap(\.images) }
        }
        return items.compactMap { item in
            if case .image(let image) = item { return image }
            return nil
        }
    }

    public var hasVisibleContent: Bool {
        if let rows {
            return rows.contains { $0.contains { $0.hasVisibleContent } }
        }
        return items.contains { item in
            switch item {
            case .image: true
            case .run(let run): !run.text.isEmpty
            case .lineBreak: false
            }
        }
    }

    /// The words a reader would hear, in source order. Images contribute their
    /// alt text. An empty fragment stays empty — a table with no words must
    /// not grow a label that claims it has some.
    public var plainText: String {
        if let rows {
            return rows.map { row in
                row.map(\.plainText).filter { !$0.isEmpty }.joined(separator: " ")
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        }
        return Self.spoken(items)
    }

    /// The words, in source order, without inventing a space the runs do not
    /// carry. An image's alt is not a run, so it gets a space at the junction
    /// only when neither side already has one. Two runs stay concatenated:
    /// `<b>A</b><b>B</b>` is "AB", and the space in `A <b>B</b>` already lives
    /// on one of the runs.
    private static func spoken(_ items: [Item]) -> String {
        var result = ""
        var previousWasImage = false
        func needsSpace(before next: String) -> Bool {
            guard let last = result.last, let first = next.first else { return false }
            return !HTMLTagScanner.isWhitespace(last) && last != "\n"
                && !HTMLTagScanner.isWhitespace(first) && first != "\n"
        }
        for item in items {
            switch item {
            case .image(let image):
                let alt = image.alt.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !alt.isEmpty else { continue }
                if needsSpace(before: alt) { result.append(" ") }
                result.append(alt)
                previousWasImage = true
            case .run(let run):
                guard !run.text.isEmpty else { continue }
                if previousWasImage, needsSpace(before: run.text) { result.append(" ") }
                result.append(run.text)
                previousWasImage = false
            case .lineBreak:
                if !result.isEmpty, !result.hasSuffix("\n") { result.append("\n") }
                previousWasImage = false
            }
        }
        return result
    }

    public init(
        alignment: Alignment,
        items: [Item],
        headingLevel: Int? = nil,
        rows: [[HTMLFlow]]? = nil,
        columnSpan: Int = 1,
        columnWidth: CGFloat? = nil,
        verticalAlignment: VerticalAlignment = .middle
    ) {
        self.alignment = alignment
        self.items = items
        self.headingLevel = headingLevel
        self.rows = rows
        self.columnSpan = columnSpan
        self.columnWidth = columnWidth
        self.verticalAlignment = verticalAlignment
    }

    /// Parses `text` as a README HTML fragment, or `nil` if it is anything
    /// else — including a tag this does not draw.
    public static func parse(_ text: String) -> HTMLFlow? {
        guard text.utf8.count <= maximumLength else { return nil }

        var scanner = HTMLTagScanner(HTMLTagScanner.trimmed(text))
        let saved = scanner.cursor
        if let (name, _, selfClosing) = scanner.openTag(), name == "table" {
            guard !selfClosing else { return nil }
            return parseTable(&scanner)
        }
        scanner.cursor = saved

        var alignment: Alignment = .leading
        var wrapper: String?
        var headingLevel: Int?

        if let (name, attributes, selfClosing) = scanner.openTag() {
            if selfClosing { return nil }
            if name == "p" || name == "div" {
                alignment = Self.alignment(from: attributes["align"])
                wrapper = name
            } else if name == "center" {
                alignment = .center
                wrapper = name
            } else if let level = Self.headingLevel(name) {
                alignment = Self.alignment(from: attributes["align"])
                headingLevel = level
                wrapper = name
            } else if name == "details" {
                guard let items = parseDetails(&scanner) else { return nil }
                scanner.skipWhitespace()
                guard scanner.isAtEnd else { return nil }
                let flow = HTMLFlow(alignment: .leading, items: trimming(items))
                return flow.hasVisibleContent ? flow : nil
            } else {
                scanner.cursor = saved
            }
        } else {
            scanner.cursor = saved
        }

        // A wrapper's closer is optional: CommonMark HTML blocks end on a
        // blank line, and a README that omitted `</p>` is still the fragment.
        // `<strong>` and `<a>` must close, or we would hide an unclosed tag.
        guard var items = parseItems(
            &scanner, href: nil, until: wrapper, closerRequired: false),
            items.count <= maximumItems
        else { return nil }

        scanner.skipWhitespace()
        guard scanner.isAtEnd else { return nil }

        items = trimming(items)
        let flow = HTMLFlow(
            alignment: alignment, items: items, headingLevel: headingLevel)
        return flow.hasVisibleContent ? flow : nil
    }

    // MARK: - Body

    /// Phrasing content until `until` closes, or until the scanner ends.
    ///
    /// `href` is inherited from an enclosing `<a>` so
    /// `<a><strong>x</strong></a>` keeps the link on the inner text.
    private static func parseItems(
        _ scanner: inout HTMLTagScanner,
        href: String?,
        until closer: String?,
        closerRequired: Bool,
        inAnchor: Bool = false
    ) -> [Item]? {
        var items: [Item] = []
        while !scanner.isAtEnd {
            if let closer, scanner.closeTag(closer) { return items }
            // A comment is markup with nothing drawn. Skipping it keeps a
            // table that marks a row with `<!-- -->`; refusing the comment
            // would put the whole table back as source.
            if HTMLComment.consume(&scanner) { continue }

            if let breakItem = takeBreak(&scanner) {
                items.append(breakItem)
                continue
            }
            if let image = HTMLImageTag.consume(&scanner) {
                items.append(.image(Self.image(from: image, href: href)))
                continue
            }
            if !inAnchor {
                switch takeAnchor(&scanner) {
                case .hit(let nested):
                    items.append(contentsOf: nested)
                    continue
                case .refuse:
                    return nil
                case .miss:
                    break
                }
            }
            if let phrase = takePhrase(&scanner, href: href, inAnchor: inAnchor) {
                items.append(contentsOf: phrase)
                continue
            }
            if let run = takeText(&scanner, href: href) {
                if !run.text.isEmpty { items.append(.run(run)) }
                continue
            }
            return nil
        }
        if closerRequired { return nil }
        return items
    }

    private static func parseDetails(_ scanner: inout HTMLTagScanner) -> [Item]? {
        scanner.skipWhitespace()
        var items: [Item] = []
        let saved = scanner.cursor
        if let (name, _, selfClosing) = scanner.openTag(), name == "summary" {
            guard !selfClosing,
                let summary = parseItems(
                    &scanner, href: nil, until: "summary", closerRequired: true)
            else { return nil }
            items = summary.map { item in
                if case .run(let run) = item {
                    return .run(
                        Run(
                            text: run.text, bold: true, italic: run.italic,
                            mono: run.mono, href: run.href))
                }
                return item
            }
            if !items.isEmpty { items.append(.lineBreak) }
        } else {
            scanner.cursor = saved
        }
        guard let body = parseItems(
            &scanner, href: nil, until: "details", closerRequired: false)
        else { return nil }
        items.append(contentsOf: body)
        return items
    }

    private static func parseTable(_ scanner: inout HTMLTagScanner) -> HTMLFlow? {
        guard let rows = parseTableRows(&scanner, until: "table"),
            rows.count <= maximumRows,
            rows.contains(where: { $0.contains { $0.hasVisibleContent } })
        else { return nil }
        scanner.skipWhitespace()
        guard scanner.isAtEnd else { return nil }
        return HTMLFlow(alignment: .leading, items: [], rows: rows)
    }

    private static func parseTableRows(
        _ scanner: inout HTMLTagScanner, until closer: String
    ) -> [[HTMLFlow]]? {
        var rows: [[HTMLFlow]] = []
        while !scanner.isAtEnd {
            scanner.skipWhitespace()
            if scanner.closeTag(closer) { return rows }
            if HTMLComment.consume(&scanner) { continue }
            let saved = scanner.cursor
            guard let (name, _, selfClosing) = scanner.openTag(), !selfClosing else {
                return nil
            }
            if name == "thead" || name == "tbody" || name == "tfoot" {
                guard let inner = parseTableRows(&scanner, until: name) else { return nil }
                rows.append(contentsOf: inner)
                continue
            }
            if name == "tr" {
                guard let row = parseTableRow(&scanner) else { return nil }
                rows.append(row)
                if rows.count > maximumRows { return nil }
                continue
            }
            scanner.cursor = saved
            return nil
        }
        return nil
    }

    private static func parseTableRow(_ scanner: inout HTMLTagScanner) -> [HTMLFlow]? {
        var cells: [HTMLFlow] = []
        var spanSum = 0
        while !scanner.isAtEnd {
            scanner.skipWhitespace()
            if scanner.closeTag("tr") { return cells }
            if HTMLComment.consume(&scanner) { continue }
            guard let (name, attributes, selfClosing) = scanner.openTag(),
                (name == "td" || name == "th"), !selfClosing
            else { return nil }
            // `rowspan` other than 1 would occupy a cell in the row below.
            // Drawing it as an ordinary cell claims that space twice. Refuse
            // the table — its source stays on the page — rather than invent
            // a grid the markup did not ask for.
            guard isUnitSpan(attributes["rowspan"]) else { return nil }
            guard let span = columnSpan(from: attributes["colspan"]) else { return nil }
            guard let items = parseItems(
                &scanner, href: nil, until: name, closerRequired: true)
            else { return nil }
            spanSum += span
            if spanSum > maximumColumns || cells.count > maximumColumns { return nil }
            var cellItems = trimming(items)
            if name == "th" {
                // A header is bold in the browser even when the author did
                // not write `<b>`. The words are the same; only the weight
                // changes, and an empty header stays empty.
                cellItems = cellItems.map { item in
                    guard case .run(let run) = item else { return item }
                    return .run(
                        Run(
                            text: run.text, bold: true, italic: run.italic,
                            mono: run.mono, href: run.href))
                }
            }
            let dimension = HTMLImageTag.dimension(from: attributes["width"] ?? "")
            cells.append(
                HTMLFlow(
                    alignment: alignment(from: attributes["align"]),
                    items: cellItems,
                    columnSpan: span,
                    columnWidth: dimension.width,
                    verticalAlignment: verticalAlignment(from: attributes["valign"])))
        }
        return nil
    }

    /// `colspan` is a positive integer no wider than the grid, or absent.
    ///
    /// `0` means "the rest of the row" in a browser and nothing we can size
    /// before the row is finished. An unreadable value is a refusal: hiding
    /// the table and then guessing its columns would draw a different grid
    /// from the one the author wrote.
    private static func columnSpan(from value: String?) -> Int? {
        guard let value else { return 1 }
        let text = value.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return 1 }
        guard let number = Int(text), (1...maximumColumns).contains(number) else { return nil }
        return number
    }

    /// `rowspan` may only be absent or `1`. See ``parseTableRow(_:)``.
    private static func isUnitSpan(_ value: String?) -> Bool {
        guard let value else { return true }
        let text = value.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || text == "1"
    }

    private static func image(from tag: HTMLImageTag, href: String?) -> Image {
        Image(
            source: tag.source, alt: tag.alt, width: tag.width,
            fillsColumn: tag.fillsColumn, href: href)
    }

    private static func takeBreak(_ scanner: inout HTMLTagScanner) -> Item? {
        let saved = scanner.cursor
        guard let (name, _, _) = scanner.openTag(), name == "br" else {
            scanner.cursor = saved
            return nil
        }
        return .lineBreak
    }

    /// An anchor, or a miss when the next tag is not `<a>`.
    ///
    /// `.refuse` is a tag this will not draw — a self-closing `<a/>`, or one
    /// that never closes. The cursor stays past it and the caller stops, so
    /// the fragment keeps its source. Returning a miss after consuming the
    /// tag would hide `<a/>` and leave the words on either side.
    private enum AnchorTake {
        case miss
        case hit([Item])
        case refuse
    }

    private static func takeAnchor(_ scanner: inout HTMLTagScanner) -> AnchorTake {
        let saved = scanner.cursor
        guard let (name, attributes, selfClosing) = scanner.openTag(), name == "a" else {
            scanner.cursor = saved
            return .miss
        }
        guard !selfClosing else { return .refuse }
        let safeHref = attributes["href"].flatMap { HTMLFlowLink.openableURL($0)?.absoluteString }
        guard let items = parseItems(
            &scanner, href: safeHref, until: "a", closerRequired: true, inAnchor: true)
        else { return .refuse }
        return .hit(items)
    }

    private static func takePhrase(
        _ scanner: inout HTMLTagScanner,
        href: String?,
        inAnchor: Bool
    ) -> [Item]? {
        let saved = scanner.cursor
        guard let (name, _, selfClosing) = scanner.openTag() else {
            scanner.cursor = saved
            return nil
        }
        let bold = name == "strong" || name == "b"
        let italic = name == "em" || name == "i"
        let mono = name == "code" || name == "kbd"
        let unwrap =
            name == "span" || name == "sub" || name == "sup" || name == "small"
            || name == "mark" || name == "u" || name == "s"
        guard (bold || italic || mono || unwrap), !selfClosing else {
            scanner.cursor = saved
            return nil
        }
        guard let inner = parseItems(
            &scanner, href: href, until: name, closerRequired: true, inAnchor: inAnchor)
        else { return nil }
        return inner.map { item in
            switch item {
            case .run(let run):
                return .run(
                    Run(
                        text: run.text,
                        bold: run.bold || bold,
                        italic: run.italic || italic,
                        mono: run.mono || mono,
                        href: run.href ?? href))
            case .image, .lineBreak:
                return item
            }
        }
    }

    private static func takeText(_ scanner: inout HTMLTagScanner, href: String?) -> Run? {
        var raw = ""
        while let next = scanner.peek(), next != "<" {
            raw.append(next)
            scanner.cursor += 1
        }
        guard !raw.isEmpty else { return nil }
        let collapsed = collapseWhitespace(HTMLEntities.decoded(raw))
        return Run(text: collapsed, bold: false, italic: false, mono: false, href: href)
    }

    /// HTML phrasing whitespace: a run of spaces is one space, and one space
    /// is kept at each end of the node when the source had one there.
    ///
    /// The space in `foo <strong>bar</strong>` belongs to the text node, not
    /// to the tags. Dropping it welds the words on the page while
    /// ``plainText`` — which used to insert a space of its own — still reads
    /// them apart. ``trimming(_:)`` removes the space that is only indentation
    /// around a break, and squeezes `A ` + ` B` back to one space.
    private static func collapseWhitespace(_ text: String) -> String {
        var result = ""
        var pending = false
        for character in text {
            if HTMLTagScanner.isWhitespace(character) {
                pending = true
                continue
            }
            if pending {
                result.append(" ")
                pending = false
            }
            result.append(character)
        }
        if pending { result.append(" ") }
        return result
    }

    private static func trimming(_ items: [Item]) -> [Item] {
        var result = items.filter { item in
            if case .run(let run) = item { return !run.text.isEmpty }
            return true
        }
        while result.first.map(isLineBreak) == true { result.removeFirst() }
        while result.last.map(isLineBreak) == true { result.removeLast() }

        for index in result.indices {
            guard case .run(let run) = result[index] else { continue }
            let atLead = index == result.startIndex
                || isLineBreak(result[result.index(before: index)])
            let atTail = index == result.index(before: result.endIndex)
                || isLineBreak(result[result.index(after: index)])
            var text = run.text
            if atLead {
                while text.first == " " { text.removeFirst() }
            }
            if atTail {
                while text.last == " " { text.removeLast() }
            }
            result[index] = replacing(run, text: text)
        }
        result.removeAll { item in
            if case .run(let run) = item { return run.text.isEmpty }
            return false
        }
        // A whitespace-only node beside a picture is the newline a README
        // uses to indent the next badge. The row already separates pictures
        // by imageGap; drawing that node is a blank text piece between chips.
        // A space that belongs to a word (`sparsl · `) is not whitespace-only
        // and stays, including when the next item is an image.
        result = result.enumerated().compactMap { index, item in
            guard case .run(let run) = item, run.text.allSatisfy({ $0 == " " }) else {
                return item
            }
            let before = index > result.startIndex ? result[result.index(before: index)] : nil
            let afterIndex = result.index(after: index)
            let after = afterIndex < result.endIndex ? result[afterIndex] : nil
            if isImage(before) || isImage(after) { return nil }
            return item
        }

        var squeezed: [Item] = []
        for item in result {
            guard case .run(let run) = item, run.text.hasPrefix(" "),
                case .run(let previous) = squeezed.last, previous.text.hasSuffix(" ")
            else {
                squeezed.append(item)
                continue
            }
            let text = String(run.text.dropFirst())
            if text.isEmpty { continue }
            squeezed.append(replacing(run, text: text))
        }
        return squeezed
    }

    private static func isLineBreak(_ item: Item) -> Bool {
        if case .lineBreak = item { return true }
        return false
    }

    private static func isImage(_ item: Item?) -> Bool {
        guard let item else { return false }
        if case .image = item { return true }
        return false
    }

    private static func replacing(_ run: Run, text: String) -> Item {
        .run(Run(text: text, bold: run.bold, italic: run.italic, mono: run.mono, href: run.href))
    }

    /// `top` and `baseline` share the top of the row. `baseline` would track
    /// the first line's baseline across cells; the row has no shared baseline
    /// once a cell holds a picture, and the top is the nearest one-line answer.
    private static func verticalAlignment(from value: String?) -> VerticalAlignment {
        switch value?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "top", "baseline": return .top
        case "bottom": return .bottom
        case "middle", "center": return .middle
        default: return .middle
        }
    }

    private static func alignment(from value: String?) -> Alignment {
        switch value?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "center", "middle": return .center
        case "right": return .trailing
        case "left": return .leading
        default: return .leading
        }
    }

    private static func headingLevel(_ name: String) -> Int? {
        guard name.count == 2, name.first == "h",
            let digit = name.last?.wholeNumberValue, (1...6).contains(digit)
        else { return nil }
        return digit
    }
}
