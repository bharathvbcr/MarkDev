//
//  HTMLFlowLayout.swift
//  MarkDevKit
//
//  A finished drawing of an HTMLFlow, safe to paint from a layout fragment.
//

import AppKit
import CoreText

/// Pieces of a README HTML fragment, already placed in the column.
///
/// Same bargain as ``TableRowLayout``: TextKit may ask a fragment to draw
/// from anywhere, so this holds `CGImage`s and `CTLine`s rather than a live
/// text system.
struct HTMLFlowLayout: @unchecked Sendable {
    enum Piece {
        case image(CGImage, CGRect)
        case badge(line: CTLine, rect: CGRect, fill: CGColor, ink: CGColor)
        case text(line: CTLine, origin: CGPoint)

        func offset(dx: CGFloat, dy: CGFloat) -> Piece {
            switch self {
            case .image(let image, let rect):
                return .image(image, rect.offsetBy(dx: dx, dy: dy))
            case .badge(let line, let rect, let fill, let ink):
                return .badge(
                    line: line, rect: rect.offsetBy(dx: dx, dy: dy), fill: fill, ink: ink)
            case .text(let line, let origin):
                return .text(
                    line: line, origin: CGPoint(x: origin.x + dx, y: origin.y + dy))
            }
        }
    }

    /// An `href` in the same space as ``pieces``: top-left origin, y down.
    ///
    /// Kept beside the pieces rather than inside ``Piece``. A link is not
    /// something the fragment paints a second time, and adding it to the
    /// enum would force every existing switch to grow a value it does not draw.
    struct LinkTarget: Equatable, Sendable {
        var rect: CGRect
        var href: String

        func offset(dx: CGFloat, dy: CGFloat) -> LinkTarget {
            LinkTarget(rect: rect.offsetBy(dx: dx, dy: dy), href: href)
        }
    }

    /// Geometry of one rendered HTML table row and its cells, in layout-local
    /// coordinates (top-left origin, y down).
    struct TableRowGeometry: Equatable, Sendable {
        var rect: CGRect
        var cells: [CGRect]
    }

    let pieces: [Piece]
    let height: CGFloat
    /// The one picture a single-image flow drew, so the zoom chip can reuse
    /// the ordinary rendered-content path.
    let primaryImage: RenderedContent?
    /// Every openable and non-openable href the fragment drew, in paint order.
    ///
    /// The scheme filter lives in ``HTMLFlowLink`` at the click, so a
    /// `javascript:` rect is still found and then refused.
    let links: [LinkTarget]
    /// Row and cell rectangles for an HTML table layout; empty for non-tables.
    let tableRows: [TableRowGeometry]

    /// The href under `point`, in this layout's own space. The later target
    /// wins when two overlap, which is the one painted on top.
    func link(at point: CGPoint) -> String? {
        for target in links.reversed() where target.rect.contains(point) {
            return target.href
        }
        return nil
    }

    /// Carried on the glyph run so a line with two links can be split back
    /// into two hit rects. `.link` is AppKit's own key and it rewrites the
    /// value; this one is left as the string that was stored.
    private static let hrefAttribute = NSAttributedString.Key("dev.markdev.html-href")

    enum Metrics {
        static let imageGap: CGFloat = 6
        static let lineGap: CGFloat = 8
        static let badgeHeight: CGFloat = 20
        static let badgePadding: CGFloat = 8
        static let badgeRadius: CGFloat = 4
    }

    /// Lays `flow` out in `columnWidth`, loading local pictures and drawing
    /// remote ones as alt-text chips. Never fetches.
    @MainActor
    static func make(
        flow: HTMLFlow,
        columnWidth: CGFloat,
        directory: URL?,
        theme: EditorTheme,
        ink: NSColor,
        appearance: NSAppearance? = nil
    ) -> HTMLFlowLayout {
        let column = max(columnWidth, 1)
        let bodyFont = flow.headingLevel.map { theme.headingFont(level: $0) } ?? theme.bodyFont
        let boldFont =
            NSFont(
                descriptor: bodyFont.fontDescriptor.withSymbolicTraits(.bold),
                size: bodyFont.pointSize) ?? .boldSystemFont(ofSize: bodyFont.pointSize)
        let italicFont =
            NSFont(
                descriptor: bodyFont.fontDescriptor.withSymbolicTraits(.italic),
                size: bodyFont.pointSize) ?? bodyFont
        let monoFont = theme.monoFont
        let badgeFont = CTFontCreateUIFontForLanguage(.smallSystem, 11, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, 11, nil)
        let effective = appearance ?? NSAppearance.currentDrawing()
        var inkColor = ink.cgColor
        var linkColor = theme.linkColor.cgColor
        var badgeFill = theme.htmlBadgeFill.cgColor
        var badgeInk = theme.secondaryColor.cgColor
        effective.performAsCurrentDrawingAppearance {
            inkColor = ink.cgColor
            linkColor = theme.linkColor.cgColor
            badgeFill = theme.htmlBadgeFill.cgColor
            badgeInk = theme.secondaryColor.cgColor
        }

        if let rows = flow.rows {
            return layoutTable(
                rows, column: column, directory: directory, theme: theme, ink: ink,
                appearance: appearance)
        }

        var pieces: [Piece] = []
        var links: [LinkTarget] = []
        var y: CGFloat = 0
        var primary: RenderedContent?
        var imageCount = 0

        let lines = split(flow.items)
        for (index, line) in lines.enumerated() {
            if index > 0 { y += Metrics.lineGap }
            var images: [HTMLFlow.Image] = []
            var runs: [HTMLFlow.Run] = []
            for item in line {
                switch item {
                case .image(let image): images.append(image)
                case .run(let run): runs.append(run)
                case .lineBreak: break
                }
            }
            if !images.isEmpty, !runs.isEmpty {
                // A name and its badge share a line (`sparsl · <img>`). Stacking
                // the picture above the words is the image-only path, and it
                // reads as a broken row the moment a cell holds both.
                let (rowPieces, rowHeight, rowPrimary, rowImages, rowLinks) = layoutMixed(
                    line, at: y, column: column, alignment: flow.alignment,
                    directory: directory,
                    bodyFont: bodyFont, boldFont: boldFont, italicFont: italicFont,
                    monoFont: monoFont, ink: inkColor, link: linkColor,
                    lineSpacing: theme.lineSpacing,
                    badgeFont: badgeFont, badgeFill: badgeFill, badgeInk: badgeInk)
                pieces.append(contentsOf: rowPieces)
                links.append(contentsOf: rowLinks)
                imageCount += rowImages
                if primary == nil { primary = rowPrimary }
                y += rowHeight
            } else if !images.isEmpty {
                let (rowPieces, rowHeight, rowPrimary, rowLinks) = layoutImages(
                    images, at: y, column: column, alignment: flow.alignment,
                    directory: directory, badgeFont: badgeFont, badgeFill: badgeFill,
                    badgeInk: badgeInk)
                pieces.append(contentsOf: rowPieces)
                links.append(contentsOf: rowLinks)
                imageCount += images.count
                if primary == nil { primary = rowPrimary }
                y += rowHeight
            } else if !runs.isEmpty {
                let (textPieces, textHeight, textLinks) = layoutText(
                    runs, at: y, column: column, alignment: flow.alignment,
                    bodyFont: bodyFont, boldFont: boldFont, italicFont: italicFont,
                    monoFont: monoFont,
                    ink: inkColor, link: linkColor, lineSpacing: theme.lineSpacing)
                pieces.append(contentsOf: textPieces)
                links.append(contentsOf: textLinks)
                y += textHeight
            }
        }

        return HTMLFlowLayout(
            pieces: pieces,
            height: max(ceil(y), 0),
            primaryImage: imageCount == 1 ? primary : nil,
            links: links,
            tableRows: [])
    }

    @MainActor
    private static func layoutTable(
        _ rows: [[HTMLFlow]],
        column: CGFloat,
        directory: URL?,
        theme: EditorTheme,
        ink: NSColor,
        appearance: NSAppearance? = nil
    ) -> HTMLFlowLayout {
        let columns = columnCount(of: rows)
        guard columns > 0 else {
            return HTMLFlowLayout(pieces: [], height: 0, primaryImage: nil, links: [], tableRows: [])
        }
        let gap = Metrics.imageGap
        let gaps = gap * CGFloat(max(columns - 1, 0))
        let widths = HTMLTableColumns.solve(
            preferred: preferredWidths(of: rows, columns: columns),
            budget: max(column - gaps, 1))
        var pieces: [Piece] = []
        var links: [LinkTarget] = []
        var rowGeometries: [TableRowGeometry] = []
        var y: CGFloat = 0
        var imageCount = 0
        var primary: RenderedContent?

        for (index, row) in rows.enumerated() {
            if index > 0 { y += gap }
            struct PlacedCell {
                var layout: HTMLFlowLayout
                var x: CGFloat
                var width: CGFloat
                var alignment: HTMLFlow.VerticalAlignment
            }
            var placed: [PlacedCell] = []
            var rowHeight: CGFloat = 0
            var x: CGFloat = 0
            var columnIndex = 0
            for cell in row {
                if columnIndex >= columns { break }
                let span = min(max(cell.columnSpan, 1), columns - columnIndex)
                let spanned = widths[columnIndex..<(columnIndex + span)].reduce(0, +)
                    + gap * CGFloat(max(span - 1, 0))
                let layout = make(
                    flow: cell, columnWidth: max(spanned, 1), directory: directory,
                    theme: theme, ink: ink, appearance: appearance)
                placed.append(
                    PlacedCell(
                        layout: layout, x: x, width: max(spanned, 1),
                        alignment: cell.verticalAlignment))
                rowHeight = max(rowHeight, layout.height)
                imageCount += cell.images.count
                if primary == nil { primary = layout.primaryImage }
                x += spanned + gap
                columnIndex += span
            }
            var cellRects: [CGRect] = []
            cellRects.reserveCapacity(placed.count)
            for cell in placed {
                let dy = y + verticalOffset(
                    cellHeight: cell.layout.height, rowHeight: rowHeight,
                    alignment: cell.alignment)
                pieces.append(contentsOf: cell.layout.pieces.map { $0.offset(dx: cell.x, dy: dy) })
                links.append(contentsOf: cell.layout.links.map { $0.offset(dx: cell.x, dy: dy) })
                cellRects.append(CGRect(x: cell.x, y: y, width: cell.width, height: max(rowHeight, 1)))
            }
            rowGeometries.append(
                TableRowGeometry(
                    rect: CGRect(x: 0, y: y, width: column, height: max(rowHeight, 1)),
                    cells: cellRects))
            y += rowHeight
        }
        return HTMLFlowLayout(
            pieces: pieces,
            height: max(ceil(y), 0),
            primaryImage: imageCount == 1 ? primary : nil,
            links: links,
            tableRows: rowGeometries)
    }

    /// Slack below a cell that is shorter than its row. Absent `valign` is
    /// middle: that is the row's own alignment, and a 48-point mark beside a
    /// five-line description otherwise sits on the first line.
    private static func verticalOffset(
        cellHeight: CGFloat, rowHeight: CGFloat, alignment: HTMLFlow.VerticalAlignment
    ) -> CGFloat {
        let slack = max(rowHeight - cellHeight, 0)
        switch alignment {
        case .top: return 0
        case .middle: return slack / 2
        case .bottom: return slack
        }
    }

    private static func split(_ items: [HTMLFlow.Item]) -> [[HTMLFlow.Item]] {
        var lines: [[HTMLFlow.Item]] = [[]]
        for item in items {
            if case .lineBreak = item {
                lines.append([])
            } else {
                lines[lines.count - 1].append(item)
            }
        }
        return lines.filter { !$0.isEmpty }
    }

    /// How many columns the grid has.
    ///
    /// A section row is one cell whose `colspan` is the width of the grid, so
    /// the count is the widest span sum, not the longest list of cells.
    private static func columnCount(of rows: [[HTMLFlow]]) -> Int {
        var count = 0
        for row in rows {
            var span = 0
            for cell in row {
                span += max(cell.columnSpan, 1)
                if span >= HTMLFlow.maximumColumns { return HTMLFlow.maximumColumns }
            }
            count = max(count, span)
        }
        return min(count, HTMLFlow.maximumColumns)
    }

    /// The point width a span-1 cell asked for, per column. Several cells
    /// naming the same column keep the widest. A spanned cell does not vote:
    /// its width is the sum of the columns it covers, which is not known yet.
    private static func preferredWidths(of rows: [[HTMLFlow]], columns: Int) -> [CGFloat?] {
        var preferred = Array<CGFloat?>(repeating: nil, count: columns)
        for row in rows {
            var column = 0
            for cell in row {
                let span = max(cell.columnSpan, 1)
                if span == 1, column < columns,
                    let width = cell.columnWidth, width.isFinite, width > 0
                {
                    preferred[column] = max(preferred[column] ?? 0, width)
                }
                column += span
                if column >= columns { break }
            }
        }
        return preferred
    }

    /// One line that holds both words and pictures, placed left to right.
    ///
    /// Image-only and text-only lines keep their own paths: a badge row is
    /// centred as a row of chips, and a tagline is a paragraph. Mixing the two
    /// is the cell `sparsl · <img alt="crates.io">`, which has to read as one
    /// line or the badge sits above the name.
    @MainActor
    private static func layoutMixed(
        _ items: [HTMLFlow.Item],
        at top: CGFloat,
        column: CGFloat,
        alignment: HTMLFlow.Alignment,
        directory: URL?,
        bodyFont: NSFont,
        boldFont: NSFont,
        italicFont: NSFont,
        monoFont: NSFont,
        ink: CGColor,
        link: CGColor,
        lineSpacing: CGFloat,
        badgeFont: CTFont,
        badgeFill: CGColor,
        badgeInk: CGColor
    ) -> (pieces: [Piece], height: CGFloat, primary: RenderedContent?, images: Int, links: [LinkTarget]) {
        enum Segment {
            case runs([HTMLFlow.Run])
            case image(HTMLFlow.Image)
        }
        var segments: [Segment] = []
        var pending: [HTMLFlow.Run] = []
        func flushRuns() {
            if !pending.isEmpty {
                segments.append(.runs(pending))
                pending = []
            }
        }
        for item in items {
            switch item {
            case .run(let run): pending.append(run)
            case .image(let image):
                flushRuns()
                segments.append(.image(image))
            case .lineBreak:
                break
            }
        }
        flushRuns()

        var pieces: [Piece] = []
        var links: [LinkTarget] = []
        var x: CGFloat = 0
        var y = top
        var rowHeight: CGFloat = 0
        var primary: RenderedContent?
        var imageCount = 0
        var rowPieceStart = 0
        var rowLinkStart = 0

        // The fitting path places each segment at the leading edge of the
        // *remaining* room and ignores the line's alignment. Shift the finished
        // row once, the way an image-only row does. A run that already wrapped
        // to the full column went through `layoutText` with the real alignment
        // and must not be shifted again.
        func alignRow() {
            guard x > 0 else { return }
            let contentWidth = max(x - Metrics.imageGap, 0)
            let slack = max(column - contentWidth, 0)
            let shift: CGFloat
            switch alignment {
            case .leading: shift = 0
            case .center: shift = slack / 2
            case .trailing: shift = slack
            }
            guard shift > 0 else { return }
            for index in rowPieceStart..<pieces.count {
                pieces[index] = pieces[index].offset(dx: shift, dy: 0)
            }
            for index in rowLinkStart..<links.count {
                links[index] = links[index].offset(dx: shift, dy: 0)
            }
        }

        func wrap() {
            alignRow()
            let occupied = rowHeight > 0 || x > 0
            y += rowHeight
            if occupied { y += Metrics.lineGap }
            x = 0
            rowHeight = 0
            rowPieceStart = pieces.count
            rowLinkStart = links.count
        }

        for segment in segments {
            switch segment {
            case .runs(let runs):
                let text = attributed(
                    runs, bodyFont: bodyFont, boldFont: boldFont, italicFont: italicFont,
                    monoFont: monoFont, ink: ink, link: link)
                var room = max(column - x, 0)
                if x > 0, !fitsOnOneLine(text, width: max(room, 1)) {
                    wrap()
                    room = column
                }
                if fitsOnOneLine(text, width: max(room, 1)) {
                    let width = visibleWidth(text, wrappingAt: max(room, 1))
                    let (textPieces, textHeight, textLinks) = layoutText(
                        runs, at: y, column: max(room, 1), alignment: .leading,
                        bodyFont: bodyFont, boldFont: boldFont, italicFont: italicFont,
                        monoFont: monoFont, ink: ink, link: link, lineSpacing: lineSpacing)
                    pieces.append(contentsOf: textPieces.map { $0.offset(dx: x, dy: 0) })
                    links.append(contentsOf: textLinks.map { $0.offset(dx: x, dy: 0) })
                    x += width + Metrics.imageGap
                    rowHeight = max(rowHeight, textHeight)
                } else {
                    if x > 0 { wrap() }
                    let (textPieces, textHeight, textLinks) = layoutText(
                        runs, at: y, column: column, alignment: alignment,
                        bodyFont: bodyFont, boldFont: boldFont, italicFont: italicFont,
                        monoFont: monoFont, ink: ink, link: link, lineSpacing: lineSpacing)
                    pieces.append(contentsOf: textPieces)
                    links.append(contentsOf: textLinks)
                    y += textHeight
                    x = 0
                    rowHeight = 0
                    rowPieceStart = pieces.count
                    rowLinkStart = links.count
                }
            case .image(let image):
                let (piece, size, content) = render(
                    image, column: column, directory: directory,
                    badgeFont: badgeFont, badgeFill: badgeFill, badgeInk: badgeInk)
                if content != nil { primary = content }
                imageCount += 1
                if x > 0, x + size.width > column { wrap() }
                pieces.append(piece.offset(dx: x, dy: y))
                if let href = image.href, !href.isEmpty {
                    links.append(
                        LinkTarget(
                            rect: CGRect(x: x, y: y, width: size.width, height: size.height),
                            href: href))
                }
                x += size.width + Metrics.imageGap
                rowHeight = max(rowHeight, size.height)
            }
        }
        alignRow()
        return (pieces, max(y + rowHeight - top, 0), primary, imageCount, links)
    }

    @MainActor
    private static func layoutImages(
        _ images: [HTMLFlow.Image],
        at top: CGFloat,
        column: CGFloat,
        alignment: HTMLFlow.Alignment,
        directory: URL?,
        badgeFont: CTFont,
        badgeFill: CGColor,
        badgeInk: CGColor
    ) -> (pieces: [Piece], height: CGFloat, primary: RenderedContent?, links: [LinkTarget]) {
        struct Placed {
            var piece: Piece
            var href: String?
            var x: CGFloat
            var y: CGFloat
            var width: CGFloat
            var height: CGFloat
        }

        var placed: [Placed] = []
        var x: CGFloat = 0
        var y = top
        var rowHeight: CGFloat = 0
        var rowStart = 0
        var primary: RenderedContent?

        func flushRow() {
            guard rowStart < placed.count else { return }
            let rowWidth = placed[rowStart...].map(\.width).reduce(0, +)
                + Metrics.imageGap * CGFloat(max(placed.count - rowStart - 1, 0))
            let shift: CGFloat
            switch alignment {
            case .leading: shift = 0
            case .center: shift = max(column - rowWidth, 0) / 2
            case .trailing: shift = max(column - rowWidth, 0)
            }
            if shift > 0 {
                for index in rowStart..<placed.count {
                    placed[index].x += shift
                }
            }
        }

        for image in images {
            let (piece, size, content) = render(
                image, column: column, directory: directory,
                badgeFont: badgeFont, badgeFill: badgeFill, badgeInk: badgeInk)
            if content != nil { primary = content }
            if x > 0, x + size.width > column {
                flushRow()
                y += rowHeight + Metrics.imageGap
                x = 0
                rowHeight = 0
                rowStart = placed.count
            }
            placed.append(
                Placed(
                    piece: piece, href: image.href, x: x, y: y,
                    width: size.width, height: size.height))
            x += size.width + Metrics.imageGap
            rowHeight = max(rowHeight, size.height)
        }
        flushRow()

        var links: [LinkTarget] = []
        let pieces: [Piece] = placed.map { item in
            let rect = CGRect(x: item.x, y: item.y, width: item.width, height: item.height)
            if let href = item.href, !href.isEmpty {
                links.append(LinkTarget(rect: rect, href: href))
            }
            switch item.piece {
            case .image(let image, _): return .image(image, rect)
            case .badge(let line, _, let fill, let ink):
                return .badge(line: line, rect: rect, fill: fill, ink: ink)
            case .text(let line, _):
                return .text(line: line, origin: CGPoint(x: item.x, y: item.y))
            }
        }
        return (pieces, y + rowHeight - top, primary, links)
    }

    @MainActor
    private static func render(
        _ image: HTMLFlow.Image,
        column: CGFloat,
        directory: URL?,
        badgeFont: CTFont,
        badgeFill: CGColor,
        badgeInk: CGColor
    ) -> (Piece, CGSize, RenderedContent?) {
        let requested: CGFloat? = image.fillsColumn ? column : image.width
        let result = RichContentRenderer.shared.image(
            at: image.source, relativeTo: directory, maxWidth: column, width: requested)
        if case .success(let content) = result, let cgImage = content.cgImage {
            return (.image(cgImage, CGRect(origin: .zero, size: content.size)), content.size, content)
        }
        let label = badgeLabel(for: image)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: badgeFont,
            .foregroundColor: NSColor(cgColor: badgeInk) ?? .secondaryLabelColor,
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: label, attributes: attributes))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        let size = CGSize(
            width: ceil(advance) + Metrics.badgePadding * 2,
            height: Metrics.badgeHeight)
        return (
            .badge(line: line, rect: CGRect(origin: .zero, size: size), fill: badgeFill, ink: badgeInk),
            size, nil)
    }

    private static func badgeLabel(for image: HTMLFlow.Image) -> String {
        let alt = image.alt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !alt.isEmpty { return alt }
        if let url = URL(string: image.source), let host = url.host, !host.isEmpty {
            return host
        }
        let name = (image.source as NSString).lastPathComponent
        return name.isEmpty ? "image" : name
    }

    private static func attributed(
        _ runs: [HTMLFlow.Run],
        bodyFont: NSFont,
        boldFont: NSFont,
        italicFont: NSFont,
        monoFont: NSFont,
        ink: CGColor,
        link: CGColor
    ) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for run in runs {
            let font: NSFont
            if run.mono { font = monoFont }
            else if run.bold { font = boldFont }
            else if run.italic { font = italicFont }
            else { font = bodyFont }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor(cgColor: run.href == nil ? ink : link)
                    ?? (run.href == nil ? .labelColor : .linkColor),
            ]
            if let href = run.href, !href.isEmpty {
                attributes[hrefAttribute] = href
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            text.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return text
    }

    /// Whether `text` breaks at or before `width` as a single line.
    private static func fitsOnOneLine(_ text: NSAttributedString, width: CGFloat) -> Bool {
        guard text.length > 0 else { return true }
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        let count = CTTypesetterSuggestLineBreak(typesetter, 0, Double(max(width, 1)))
        return count >= text.length
    }

    /// The visible advance of the first line of `text` wrapped at `width`.
    private static func visibleWidth(_ text: NSAttributedString, wrappingAt width: CGFloat) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        var count = CTTypesetterSuggestLineBreak(typesetter, 0, Double(max(width, 1)))
        if count <= 0 { count = 1 }
        count = min(count, text.length)
        let line = CTTypesetterCreateLine(typesetter, CFRange(location: 0, length: count))
        let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        return max(advance - CGFloat(CTLineGetTrailingWhitespaceWidth(line)), 0)
    }

    private static func layoutText(
        _ runs: [HTMLFlow.Run],
        at top: CGFloat,
        column: CGFloat,
        alignment: HTMLFlow.Alignment,
        bodyFont: NSFont,
        boldFont: NSFont,
        italicFont: NSFont,
        monoFont: NSFont,
        ink: CGColor,
        link: CGColor,
        lineSpacing: CGFloat
    ) -> (pieces: [Piece], height: CGFloat, links: [LinkTarget]) {
        let text = attributed(
            runs, bodyFont: bodyFont, boldFont: boldFont, italicFont: italicFont,
            monoFont: monoFont, ink: ink, link: link)
        guard text.length > 0 else { return ([], 0, []) }

        let typesetter = CTTypesetterCreateWithAttributedString(text)
        var start = 0
        var y = top
        var pieces: [Piece] = []
        var links: [LinkTarget] = []
        let length = text.length

        while start < length {
            var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(column))
            if count <= 0 { count = 1 }
            let range = CFRange(location: start, length: min(count, length - start))
            let line = CTTypesetterCreateLine(typesetter, range)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let advance = CGFloat(
                CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let visible = max(advance - CGFloat(CTLineGetTrailingWhitespaceWidth(line)), 0)
            let slack = max(column - visible, 0)
            let x: CGFloat
            switch alignment {
            case .leading: x = 0
            case .center: x = slack / 2
            case .trailing: x = slack
            }
            let baseline = CGPoint(x: x, y: y + ascent)
            pieces.append(.text(line: line, origin: baseline))
            links.append(contentsOf: linkTargets(in: line, baseline: baseline, ascent: ascent, descent: descent))
            y += ascent + descent + leading + lineSpacing
            start = range.location + range.length
        }
        return (pieces, max(y - lineSpacing - top, 0), links)
    }

    /// One rect per linked glyph run. The baseline is where the line is drawn;
    /// the rect's top is one ascent above it, in the y-down space `draw` uses.
    private static func linkTargets(
        in line: CTLine, baseline: CGPoint, ascent: CGFloat, descent: CGFloat
    ) -> [LinkTarget] {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return [] }
        var targets: [LinkTarget] = []
        for run in runs {
            guard let attributes = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any],
                let href = attributes[hrefAttribute] as? String, !href.isEmpty,
                CTRunGetGlyphCount(run) > 0
            else { continue }
            var position = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
            var runAscent: CGFloat = 0
            var runDescent: CGFloat = 0
            let width = CGFloat(
                CTRunGetTypographicBounds(
                    run, CFRange(location: 0, length: 0), &runAscent, &runDescent, nil))
            guard width > 0 else { continue }
            let rect = CGRect(
                x: baseline.x + position.x,
                y: baseline.y - max(runAscent, ascent),
                width: width,
                height: max(runAscent, ascent) + max(runDescent, descent))
            targets.append(LinkTarget(rect: rect, href: href))
        }
        return targets
    }

    /// Paints the pieces with their top-left at `origin`.
    func draw(in context: CGContext, at origin: CGPoint) {
        for piece in pieces {
            switch piece {
            case .image(let image, let rect):
                let placed = rect.offsetBy(dx: origin.x, dy: origin.y)
                context.saveGState()
                context.translateBy(x: 0, y: placed.midY)
                context.scaleBy(x: 1, y: -1)
                context.translateBy(x: 0, y: -placed.midY)
                context.draw(image, in: placed)
                context.restoreGState()
            case .badge(let line, let rect, let fill, _):
                let placed = rect.offsetBy(dx: origin.x, dy: origin.y)
                context.saveGState()
                context.setFillColor(fill)
                context.addPath(
                    CGPath(
                        roundedRect: placed,
                        cornerWidth: Metrics.badgeRadius,
                        cornerHeight: Metrics.badgeRadius,
                        transform: nil))
                context.fillPath()
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context.textPosition = CGPoint(
                    x: placed.minX + Metrics.badgePadding,
                    y: placed.minY + (placed.height + ascent - descent) / 2)
                CTLineDraw(line, context)
                context.restoreGState()
            case .text(let line, let baseline):
                context.saveGState()
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context.textPosition = CGPoint(
                    x: origin.x + baseline.x, y: origin.y + baseline.y)
                CTLineDraw(line, context)
                context.restoreGState()
            }
        }
    }
}

/// Column widths for an HTML table.
///
/// A fixed column is a span-1 cell that named a point width. Flexible columns
/// share whatever is left. A fixed column that already fits is not stretched:
/// a 72-point icon column stays 72 beside prose that fills the rest. When the
/// fixed columns themselves overflow, every column scales down together after
/// the flexible ones have been given a floor.
struct HTMLTableColumns {
    /// The narrowest a flexible column is seeded to before an overflow scales
    /// the whole grid. The same floor the equal-column layout used to apply,
    /// and only on the path that is already too wide.
    static let flexibleFloor: CGFloat = 24

    static func solve(preferred: [CGFloat?], budget: CGFloat) -> [CGFloat] {
        let count = preferred.count
        guard count > 0, budget.isFinite, budget > 0 else {
            return Array(repeating: 0, count: count)
        }
        let fixed = preferred.map { value in
            guard let value, value.isFinite, value > 0 else { return false }
            return true
        }
        let fixedSum = zip(preferred, fixed).reduce(CGFloat(0)) { sum, pair in
            guard pair.1, let width = pair.0 else { return sum }
            return sum + width
        }
        let flexible = fixed.filter { !$0 }.count
        if flexible == 0 {
            return fit(preferred.map { $0 ?? 0 }, to: budget)
        }
        if fixedSum < budget {
            let share = (budget - fixedSum) / CGFloat(flexible)
            return zip(preferred, fixed).map { pair in
                pair.1 ? (pair.0 ?? 0) : share
            }
        }
        let floor = min(flexibleFloor, budget / CGFloat(count))
        let seeded = zip(preferred, fixed).map { pair in
            pair.1 ? (pair.0 ?? 0) : floor
        }
        return fit(seeded, to: budget)
    }

    /// Scales `widths` down so they sum to `budget`. A sum that already fits
    /// is returned unchanged: a short icon column is not stretched to the page.
    private static func fit(_ widths: [CGFloat], to budget: CGFloat) -> [CGFloat] {
        let sum = widths.reduce(0, +)
        guard sum > budget, sum > 0, budget.isFinite else { return widths }
        let scale = budget / sum
        return widths.map { $0 * scale }
    }
}

/// Which HTML `href`s a click may open.
///
/// The editor is not a browser. `javascript:` and `file:` stay on the page;
/// a scheme-less path is a vault link and belongs to the document follower,
/// which an HTML fragment does not have.
enum HTMLFlowLink {
    /// The URL to hand NSWorkspace for an inline HTML `href`, or nil. The Rust
    /// policy reads `href` as written and must call it external; the parsed
    /// URL must then also carry one of the four schemes this panel opens.
    static func openableURL(_ href: String) -> URL? {
        switch URLPolicy.classify(href) {
        case .externalHttp, .externalAction: break
        default: return nil
        }
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        switch url.scheme?.lowercased() {
        case "http", "https", "mailto", "tel": return url
        default: return nil
        }
    }
}
