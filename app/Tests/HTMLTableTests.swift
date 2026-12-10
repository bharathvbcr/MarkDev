//
//  HTMLTableTests.swift
//  MarkDevKitTests
//
//  A GitHub README project table: colspan, a sized icon column, a local SVG,
//  a remote badge beside a name, and the blank lines CommonMark inserts
//  between the rows.
//

import AppKit
import XCTest

@testable import MarkDevKit

@MainActor
final class HTMLTableTests: XCTestCase {

    // MARK: - Parsing

    func testAProjectTableReadsSpansWidthsLinksAndEntities() throws {
        let flow = try XCTUnwrap(HTMLFlow.parse(Self.compactPortfolio))
        let rows = try XCTUnwrap(flow.rows)
        XCTAssertEqual(rows.count, 4)

        let header = rows[0]
        XCTAssertEqual(header.count, 3)
        XCTAssertEqual(header[0].columnSpan, 1)
        XCTAssertEqual(header[0].columnWidth, 72)
        XCTAssertTrue(header[0].items.isEmpty, "an empty icon header is still a column")
        XCTAssertEqual(header[0].alignment, .center)
        let project = try run(header[1], text: "Project")
        XCTAssertTrue(project.bold, "a header is bold without a <b>")
        XCTAssertEqual(header[1].alignment, .leading)

        let section = rows[1]
        XCTAssertEqual(section.count, 1)
        XCTAssertEqual(section[0].columnSpan, 3)
        XCTAssertEqual(try run(section[0], text: "Kernels").text, "Kernels")

        let icon = try image(rows[2][0])
        XCTAssertEqual(icon.source, "assets/MANVI.svg")
        XCTAssertEqual(icon.alt, "MANVI")
        XCTAssertEqual(icon.width, 48)
        XCTAssertFalse(icon.fillsColumn)

        let name = try run(rows[2][1], text: "tessl")
        XCTAssertTrue(name.bold)
        XCTAssertEqual(name.href, "https://github.com/bharathvbcr/tessl")
        let code = try run(rows[2][1], text: "matmul2d")
        XCTAssertTrue(code.mono)
        XCTAssertFalse(code.bold)

        let badge = try image(rows[3][1])
        XCTAssertTrue(
            badge.source.contains("&color=8B0000"),
            "an ampersand in a shields query is not an entity: \(badge.source)")
        XCTAssertEqual(badge.alt, "sparsl on crates.io")
        XCTAssertFalse(badge.fillsColumn)
        let engines = try run(rows[3][1], textContaining: "boundaries")
        XCTAssertTrue(engines.text.contains("Engines & boundaries"), engines.text)
        XCTAssertFalse(engines.text.contains("&amp;"))

        XCTAssertTrue(flow.plainText.contains("Kernels"))
        XCTAssertTrue(flow.plainText.contains("matmul2d"))
        XCTAssertTrue(flow.plainText.contains("MANVI"))
        XCTAssertFalse(flow.plainText.isEmpty)
    }

    func testCommentsInsideATableAreSkipped() throws {
        let between = try XCTUnwrap(
            HTMLFlow.parse(
                "<table><tr><td>A</td></tr><!-- marker --><tr><td>B</td></tr></table>"))
        XCTAssertEqual(between.rows?.count, 2)
        XCTAssertEqual(between.plainText, "A\nB")

        let inside = try XCTUnwrap(
            HTMLFlow.parse(#"<table><tr><td>A <!-- hidden --> B</td></tr></table>"#))
        XCTAssertEqual(inside.plainText, "A B")
        XCTAssertEqual(drawn(inside.rows!.first!.first!), "A B")

        // The comment does not close the cell, and it contributes no space.
        // `A` and `B` stay one word; the spaced comment above is the case
        // that keeps a word break.
        let disguised = try XCTUnwrap(
            HTMLFlow.parse("<table><tr><td>A<!-- </td> -->B</td></tr></table>"))
        XCTAssertEqual(disguised.plainText, "AB")
        XCTAssertEqual(drawn(disguised.rows!.first!.first!), "AB")

        XCTAssertNil(
            HTMLFlow.parse("<table><tr><td>A<!--</td></tr></table>"),
            "an unterminated comment does not end the cell, and it does not parse")
    }

    func testATableThatCannotBeDrawnKeepsItsSource() {
        let refused = [
            #"<table><tr><td colspan="0">x</td></tr></table>"#,
            #"<table><tr><td colspan="-1">x</td></tr></table>"#,
            #"<table><tr><td colspan="banana">x</td></tr></table>"#,
            #"<table><tr><td colspan="13">x</td></tr></table>"#,
            #"<table><tr><td rowspan="2">x</td></tr></table>"#,
            #"<table><tr><td rowspan="0">x</td></tr></table>"#,
            "<table><tr><td><table><tr><td>x</td></tr></table></td></tr></table>",
            "<table><tr><td><script>x</script></td></tr></table>",
            "<table><tr><td/></tr></table>",
            "<table/>",
            "<table></table>",
            "<table><tr></tr></table>",
            "<table><tr><td>x</td></tr></table> trailing",
        ]
        for markup in refused {
            XCTAssertNil(HTMLFlow.parse(markup), markup)
            XCTAssertTrue(flows(in: markup).isEmpty, markup)
        }

        let kept = HTMLFlow.parse(
            #"<table><tr><td rowspan="1" width="72px">ok</td></tr></table>"#)
        XCTAssertEqual(kept?.rows?.first?.first?.columnWidth, 72)
        let dropped = HTMLFlow.parse(
            #"<table><tr><td width="-5">ok</td><td width="nan">n</td><td width="100%">p</td></tr></table>"#)
        XCTAssertEqual(dropped?.rows?.first?.map(\.columnWidth), [nil, nil, nil])
    }

    func testRowAndStitchBounds() {
        let fit = (0..<HTMLFlow.maximumRows).map { "<tr><td>\($0)</td></tr>" }.joined()
        XCTAssertEqual(HTMLFlow.parse("<table>\(fit)</table>")?.rows?.count, HTMLFlow.maximumRows)
        let over = fit + "<tr><td>more</td></tr>"
        XCTAssertNil(HTMLFlow.parse("<table>\(over)</table>"))

        let capped = splitRows(count: HTMLFlow.maximumStitchedBlocks) + "\n\nAfter."
        XCTAssertTrue(
            flows(in: capped).isEmpty,
            "a closer past the stitch cap is source, not a partial table")
        XCTAssertFalse(hiddenRanges(in: capped).contains("After."))

        let within = splitRows(count: 3)
        let drawn = flows(in: within)
        XCTAssertEqual(drawn.count, 1)
        XCTAssertEqual(drawn[0].blocks.count, 1 + 3 + 1, "opener, three rows, closer")
        XCTAssertTrue(drawn[0].plainText.contains("row0"))
        XCTAssertTrue(drawn[0].plainText.contains("row2"))
    }

    func testBlankLinesStitchIntoOneTableAndStopAtProse() throws {
        let source = "Before.\n\n\(Self.splitPortfolio)\n\nAfter."
        let text = source as NSString
        let rendered = RenderedBlocks(document: ParsedDocument.parse(source), text: text)
        let tables = rendered.entries.filter { entry in
            if case .htmlFlow = entry.content.kind { return true }
            return false
        }
        XCTAssertEqual(tables.count, 1)
        let table = try XCTUnwrap(tables.first)
        XCTAssertGreaterThan(table.blocks.count, 1, "CommonMark split the rows; the entry covers each")
        let hidden = text.substring(with: table.range)
        XCTAssertTrue(hidden.contains("<table"))
        XCTAssertTrue(hidden.contains("</table>"))
        XCTAssertFalse(hidden.contains("Before."))
        XCTAssertFalse(hidden.contains("After."))
        XCTAssertNotNil(HTMLFlow.parse(hidden), "what was collapsed has to be the table")
        assertOnlyMarkupOrWhitespace(table.range, in: source)

        XCTAssertTrue(rendered.collapsedRanges(revealed: []).contains { $0 == table.range })
        let later = table.blocks.last ?? -1
        XCTAssertTrue(
            rendered.collapsedRanges(revealed: [later]).isEmpty,
            "a caret in a later row reveals every stitched block")
        let gap = text.range(of: "</tr>\n\n<tr>")
        XCTAssertNotEqual(gap.location, NSNotFound)
        let onBlank = NSRange(location: gap.location + 6, length: 0)
        XCTAssertTrue(
            rendered.collapsedRanges(revealed: [], selection: onBlank).isEmpty,
            "a caret on the blank line between rows is inside the table")
        XCTAssertFalse(
            rendered.collapsedRanges(revealed: [], selection: NSRange(location: 0, length: 0)).isEmpty,
            "a caret in the paragraph before the table leaves it drawn")
    }

    func testAnUnclosedTableDoesNotSwallowWhatFollows() {
        let cases = [
            "<table>\n<tr><td>A</td></tr>\n\nNot a row.\n\n</table>",
            "<table>\n\n## A heading\n\n</table>",
            """
            <table><tr><td>One</td></tr></table>

            <table><tr><td>Two</td></tr></table>
            """,
            """
            <table>

            <tr><td>One</td></tr>

            </table>

            <table>

            <tr><td>Two</td></tr>

            </table>
            """,
        ]
        for source in cases {
            for entry in flows(in: source) {
                let hidden = (source as NSString).substring(with: entry.range)
                XCTAssertFalse(hidden.contains("Not a row."), source)
                XCTAssertFalse(hidden.contains("A heading"), source)
                XCTAssertFalse(
                    hidden.contains("One") && hidden.contains("Two"),
                    "two tables became one: \(hidden)")
                assertOnlyMarkupOrWhitespace(entry.range, in: source)
            }
        }
        let split = flows(in: cases[3])
        XCTAssertEqual(split.count, 2)
        XCTAssertTrue(split[0].plainText.contains("One"))
        XCTAssertFalse(split[0].plainText.contains("Two"))
        XCTAssertTrue(split[1].plainText.contains("Two"))
    }

    func testMutationsNeverHideTheProseAroundATable() {
        var generator = SeededGenerator(seed: 0x7AB1E)
        let alphabet = Array(#"<>/"'= &;#abcdefghijklmnopqrstuvwxyz0123456789.%-:()"#) + ["\n"]
        let seed = Self.compactPortfolio

        for step in 0..<500 {
            var characters = Array(seed)
            let edits = Int.random(in: 1...6, using: &generator)
            for _ in 0..<edits {
                guard !characters.isEmpty else { break }
                let position = Int.random(in: 0..<characters.count, using: &generator)
                switch Int.random(in: 0..<3, using: &generator) {
                case 0:
                    characters.remove(at: position)
                case 1:
                    characters.insert(
                        alphabet[Int.random(in: 0..<alphabet.count, using: &generator)],
                        at: position)
                default:
                    characters[position] =
                        alphabet[Int.random(in: 0..<alphabet.count, using: &generator)]
                }
            }
            let source = "keep this line\n\n\(String(characters))\n\nand this one\n"
            let text = source as NSString
            let rendered = RenderedBlocks(document: ParsedDocument.parse(source), text: text)
            for entry in rendered.entries {
                let hidden = text.substring(with: entry.range)
                switch entry.content.kind {
                case .htmlFlow:
                    XCTAssertNotNil(HTMLFlow.parse(hidden), "step \(step) hid \(hidden)")
                case .image:
                    XCTAssertNotNil(HTMLImageTag.parse(hidden), "step \(step) hid \(hidden)")
                case .htmlComment:
                    XCTAssertTrue(HTMLComment.parse(hidden), "step \(step) hid \(hidden)")
                default:
                    continue
                }
                XCTAssertFalse(
                    hidden.contains("keep this line") || hidden.contains("and this one"),
                    "step \(step) hid the prose around the table")
                assertOnlyMarkupOrWhitespace(entry.range, in: source, context: "step \(step)")
            }
        }
    }

    // MARK: - Columns and lines

    func testColumnWidthsKeepAFixedIconColumn() {
        XCTAssertEqual(
            HTMLTableColumns.solve(preferred: [72, nil, nil], budget: 628),
            [72, 278, 278])
        XCTAssertEqual(
            HTMLTableColumns.solve(preferred: [nil, nil, nil], budget: 300),
            [100, 100, 100])
        XCTAssertEqual(HTMLTableColumns.solve(preferred: [72], budget: 600), [72])
        XCTAssertEqual(HTMLTableColumns.solve(preferred: [72, 40], budget: 600), [72, 40])
        XCTAssertEqual(HTMLTableColumns.solve(preferred: [100, 100], budget: 50), [25, 25])
        XCTAssertEqual(HTMLTableColumns.solve(preferred: [], budget: 10), [])

        let floor = HTMLTableColumns.flexibleFloor
        let seeded = 900 + floor
        let scale = 200 / seeded
        let scaled = HTMLTableColumns.solve(preferred: [900, nil], budget: 200)
        XCTAssertEqual(scaled[0], 900 * scale, accuracy: 0.001)
        XCTAssertEqual(scaled[1], floor * scale, accuracy: 0.001)

        for budget in [CGFloat.nan, .infinity, -.infinity, -5, 0] {
            XCTAssertEqual(
                HTMLTableColumns.solve(preferred: [72, nil, nil], budget: budget),
                [0, 0, 0])
        }
        XCTAssertEqual(
            HTMLTableColumns.solve(preferred: [-5, nil], budget: 80),
            [40, 40],
            "a negative width is not a fixed column")
    }

    func testTheIconColumnStaysNarrowAndABadgeSitsBesideItsName() throws {
        let directory = try directory()
        try writeSVG(named: "assets/MANVI.svg", to: directory)
        let flow = try XCTUnwrap(HTMLFlow.parse(Self.compactPortfolio))
        let layout = HTMLFlowLayout.make(
            flow: flow, columnWidth: 640, directory: directory,
            theme: .standard, ink: .labelColor)

        var icon: CGRect?
        var badges: [CGRect] = []
        var text: [(CGPoint, CTLine)] = []
        for piece in layout.pieces {
            switch piece {
            case .image(_, let rect): icon = rect
            case .badge(_, let rect, _, _): badges.append(rect)
            case .text(let line, let origin): text.append((origin, line))
            }
        }
        let mark = try XCTUnwrap(icon, "a local SVG is drawn, not chipped")
        XCTAssertEqual(mark.width, 48, accuracy: 1)
        XCTAssertEqual(mark.height, 48, accuracy: 1)
        XCTAssertEqual(mark.minX, (72 - 48) / 2, accuracy: 1, "the 72-point column centres a 48-point mark")

        let beside = try XCTUnwrap(
            badges.first { $0.minX > 78 },
            "the crates.io badge belongs in the project column, not the icon column")
        XCTAssertTrue(
            text.contains { origin, _ in
                origin.x >= 78 && origin.x < beside.minX && origin.y < beside.maxY + 12
                    && origin.y > beside.minY - 4
            },
            "the name and the badge share a line")

        XCTAssertTrue(
            text.contains { origin, _ in origin.y > 30 && origin.x > 180 },
            "the section row spans the grid instead of sitting in the icon column")
        XCTAssertLessThan(layout.height, 2_000)
    }

    /// A short section word can sit in the icon column and still look placed.
    /// A line wider than that column cannot: wrapped into 72 points, no run
    /// would measure more than the column.
    func testASectionRowIsWiderThanTheIconColumn() throws {
        let markup = """
            <table><tr><th width="72"></th><th>Project</th></tr>\
            <tr><td colspan="2">Kernels and engines that do not fit an icon column</td></tr></table>
            """
        let flow = try XCTUnwrap(HTMLFlow.parse(markup))
        let layout = HTMLFlowLayout.make(
            flow: flow, columnWidth: 640, directory: nil,
            theme: .standard, ink: .labelColor)
        let widest = layout.pieces.map { piece -> CGFloat in
            guard case .text(let line, _) = piece else { return 0 }
            return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }.max() ?? 0
        XCTAssertGreaterThan(widest, 72, "section advance \(widest)")
    }

    /// The space between two tags is part of the sentence. `plainText` used
    /// to insert one while the drawn runs had already thrown it away, so the
    /// page read `tessl·tessl.vbcr.dev` and VoiceOver read the words apart.
    func testTheSpaceBetweenTagsIsDrawn() throws {
        let flow = try XCTUnwrap(HTMLFlow.parse(Self.compactPortfolio))
        let rows = try XCTUnwrap(flow.rows)
        XCTAssertEqual(
            drawn(rows[2][1]),
            "tessl · tessl.vbcr.dev\nMetal kernels. A matmul2d engine.")
        XCTAssertEqual(
            drawn(rows[3][1]),
            "sparsl · \nEngines & boundaries. A Device exists.")
        XCTAssertTrue(flow.plainText.contains("tessl · tessl.vbcr.dev"), flow.plainText)
        XCTAssertTrue(
            flow.plainText.contains("Metal kernels. A matmul2d engine."), flow.plainText)
        XCTAssertTrue(
            flow.plainText.contains("Engines & boundaries. A Device exists."), flow.plainText)

        let spaced = try XCTUnwrap(HTMLFlow.parse("<p>foo <strong>bar</strong> baz</p>"))
        XCTAssertEqual(drawn(spaced), "foo bar baz")
        XCTAssertEqual(spaced.plainText, "foo bar baz")

        let welded = try XCTUnwrap(HTMLFlow.parse("<p><b>A</b><b>B</b></p>"))
        XCTAssertEqual(drawn(welded), "AB")
        XCTAssertEqual(welded.plainText, "AB")
        XCTAssertEqual(HTMLFlow.parse("<p>foo  bar</p>")?.plainText, "foo bar")
    }

    /// A browser middle-aligns a table row. The icon used to sit on the first
    /// line of a description several lines tall.
    func testACellSitsOnTheRowMiddleUnlessValignSaysOtherwise() throws {
        let directory = try directory()
        try writeSVG(named: "assets/mark.svg", to: directory)
        let lines = "one<br/>two<br/>three<br/>four<br/>five"
        let middle = try placedIcon(beside: lines, valign: nil, directory: directory)
        let top = try placedIcon(beside: lines, valign: "top", directory: directory)
        XCTAssertEqual(middle.icon.midY, middle.textMid, accuracy: 14)
        XCTAssertLessThan(top.icon.midY, top.textMid - 15)
    }

    /// A line that holds both words and a picture still honours `align`.
    /// Image-only and text-only lines already did; the mixed line was forced
    /// to the leading edge.
    func testAMixedLineKeepsItsAlignment() throws {
        let flow = try XCTUnwrap(
            HTMLFlow.parse(
                #"<p align="center">Name <img src="https://example.com/a.svg" alt="badge" width="48"></p>"#
            ))
        let layout = HTMLFlowLayout.make(
            flow: flow, columnWidth: 400, directory: nil,
            theme: .standard, ink: .labelColor)
        let origin = layout.pieces.compactMap { piece -> CGPoint? in
            if case .text(_, let origin) = piece { return origin }
            return nil
        }.first
        XCTAssertGreaterThan(origin?.x ?? 0, 40, "centred mixed line, origin \(String(describing: origin))")
    }

    /// A click lands on the rect that was drawn, and only a web, mail, or
    /// telephone href is something this panel will open.
    func testADrawnLinkIsHittableAndOnlyWebSchemesOpen() throws {
        let flow = try XCTUnwrap(HTMLFlow.parse(Self.compactPortfolio))
        let layout = HTMLFlowLayout.make(
            flow: flow, columnWidth: 640, directory: nil,
            theme: .standard, ink: .labelColor)
        let tessl = try XCTUnwrap(
            layout.links.first { $0.href == "https://github.com/bharathvbcr/tessl" },
            "hrefs \(layout.links.map(\.href))")
        XCTAssertEqual(
            layout.link(at: CGPoint(x: tessl.rect.midX, y: tessl.rect.midY)), tessl.href)
        XCTAssertNil(layout.link(at: CGPoint(x: -8, y: -8)))
        let beside = CGPoint(x: tessl.rect.minX - 2, y: tessl.rect.midY)
        if tessl.rect.minX >= 2 {
            XCTAssertNotEqual(layout.link(at: beside), tessl.href)
        }

        let badge = try XCTUnwrap(
            layout.links.first { $0.href == "https://crates.io/crates/sparsl" },
            "hrefs \(layout.links.map(\.href))")
        XCTAssertEqual(
            layout.link(at: CGPoint(x: badge.rect.midX, y: badge.rect.midY)), badge.href)

        let tall = """
            <table><tr>\
            <td><a href="https://example.com/name">Name</a></td>\
            <td>one<br/>two<br/>three<br/>four<br/>five</td>\
            </tr></table>
            """
        let middle = HTMLFlowLayout.make(
            flow: try XCTUnwrap(HTMLFlow.parse(tall)), columnWidth: 640, directory: nil,
            theme: .standard, ink: .labelColor)
        let top = HTMLFlowLayout.make(
            flow: try XCTUnwrap(
                HTMLFlow.parse(tall.replacingOccurrences(of: "<td><a", with: #"<td valign="top"><a"#))),
            columnWidth: 640, directory: nil, theme: .standard, ink: .labelColor)
        let middleRect = try XCTUnwrap(middle.links.first).rect
        let topRect = try XCTUnwrap(top.links.first).rect
        XCTAssertEqual(
            middle.link(at: CGPoint(x: middleRect.midX, y: middleRect.midY)),
            "https://example.com/name")
        XCTAssertGreaterThan(middleRect.midY, topRect.midY + 15)

        let mixed = try XCTUnwrap(
            HTMLFlow.parse(
                #"<p align="center"><a href="https://example.com/a">Name</a> <img src="https://example.com/a.svg" alt="badge" width="48"></p>"#
            ))
        let mixedLayout = HTMLFlowLayout.make(
            flow: mixed, columnWidth: 400, directory: nil,
            theme: .standard, ink: .labelColor)
        let name = try XCTUnwrap(
            mixedLayout.links.first { $0.href == "https://example.com/a" },
            "hrefs \(mixedLayout.links.map(\.href))")
        XCTAssertGreaterThan(name.rect.minX, 40, "centred link rect \(name.rect)")
        XCTAssertEqual(
            mixedLayout.link(at: CGPoint(x: name.rect.midX, y: name.rect.midY)), name.href)

        XCTAssertEqual(HTMLFlowLink.openableURL("https://example.com/a")?.scheme, "https")
        XCTAssertEqual(HTMLFlowLink.openableURL(" mailto:a@b.example ")?.scheme, "mailto")
        XCTAssertEqual(HTMLFlowLink.openableURL("tel:+15551212")?.scheme, "tel")
        XCTAssertNil(HTMLFlowLink.openableURL("javascript:alert(1)"))
        XCTAssertNil(HTMLFlowLink.openableURL("JAVASCRIPT:alert(1)"))
        XCTAssertNil(HTMLFlowLink.openableURL("file:///tmp/note.md"))
        XCTAssertNil(HTMLFlowLink.openableURL("notes/a.md"))
        XCTAssertNil(HTMLFlowLink.openableURL(""))
        XCTAssertNil(HTMLFlowLink.openableURL("data:text/html,hello"))
        XCTAssertNil(HTMLFlowLink.openableURL("applescript://com.apple.scripteditor"))
        XCTAssertNil(HTMLFlowLink.openableURL("custom-scheme:foo"))

        for disallowed in [
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "data:text/html,hello",
            "applescript://com.apple.scripteditor",
            "custom-scheme:foo",
            "file:///tmp/note.md",
        ] {
            let parsed = try XCTUnwrap(
                HTMLFlow.parse(#"<p><a href="\#(disallowed)">Click</a></p>"#),
                disallowed)
            for item in parsed.items {
                if case .run(let run) = item {
                    XCTAssertNil(run.href, "disallowed scheme leaked into HTMLFlow.Run: \(disallowed)")
                }
                if case .image(let image) = item {
                    XCTAssertNil(image.href, "disallowed scheme leaked into HTMLFlow.Image: \(disallowed)")
                }
            }
            let layout = HTMLFlowLayout.make(
                flow: parsed, columnWidth: 400, directory: nil,
                theme: .standard, ink: .labelColor)
            XCTAssertTrue(layout.links.isEmpty, "disallowed scheme produced a clickable link: \(disallowed)")
        }

        let allowedFlow = try XCTUnwrap(
            HTMLFlow.parse(#"<p><a href="https://example.com/ok">Safe</a></p>"#))
        let allowedRun = allowedFlow.items.compactMap { item -> HTMLFlow.Run? in
            if case .run(let run) = item { return run }
            return nil
        }.first
        XCTAssertEqual(allowedRun?.href, "https://example.com/ok")
    }

    func testTheEditorDrawsTheSplitTableAndBringsItBackForTheCaret() throws {
        let directory = try directory()
        try writeSVG(named: "assets/MANVI.svg", to: directory)
        let source = "Before.\n\n\(Self.splitPortfolio)\n\nAfter."
        let view = view(source, directory: directory)
        let flow = try XCTUnwrap(fragments(view).compactMap(\.htmlFlow).first)
        XCTAssertGreaterThan(flow.height, 40)

        var sawImage = false
        var sawBadge = false
        for piece in flow.pieces {
            switch piece {
            case .image(_, let rect):
                sawImage = true
                XCTAssertEqual(rect.width, 48, accuracy: 2)
                XCTAssertLessThan(rect.minX, 40)
            case .badge:
                sawBadge = true
            case .text:
                break
            }
        }
        XCTAssertTrue(sawImage, "the local SVG is on the page")
        XCTAssertTrue(sawBadge, "the remote badge is a chip, never fetched")

        let storage = try XCTUnwrap(view.textStorage)
        let tableTag = (source as NSString).range(of: "<table")
        let hidden = storage.attribute(.font, at: tableTag.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(hidden?.pointSize ?? 0, EditorTheme.hiddenMarkerFontSize, accuracy: 0.001)
        for word in ["Before.", "After."] {
            let range = (source as NSString).range(of: word)
            let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
            XCTAssertGreaterThan(font?.pointSize ?? 0, 10, "\(word) stays prose")
        }
        let spoken = fragments(view).compactMap { $0.accessibilityLabel() }.joined(separator: "\n")
        XCTAssertTrue(spoken.contains("Kernels"), spoken)
        XCTAssertTrue(spoken.contains("tessl"), spoken)

        let kernels = (source as NSString).range(of: "Kernels")
        view.mode = .livePreview
        view.setSelectedRange(NSRange(location: kernels.location, length: 0))
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        XCTAssertFalse(view.hiddenRanges.covers(tableTag), "the caret in a later row shows the tags")
        XCTAssertTrue(fragments(view).allSatisfy { $0.htmlFlow == nil })

        // Collapse again before placing the caret, so it has to land inside
        // hidden source rather than inherit a reveal from the previous caret.
        view.mode = .reading
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.mode = .livePreview
        let gap = (source as NSString).range(of: "</tr>\n\n<tr>")
        XCTAssertNotEqual(gap.location, NSNotFound)
        view.setSelectedRange(NSRange(location: gap.location + 6, length: 0))
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        XCTAssertFalse(view.hiddenRanges.covers(tableTag), "the caret on a blank line shows the tags")

        view.mode = .reading
        view.setSelectedRange(NSRange(location: kernels.location, length: 0))
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        XCTAssertTrue(view.hiddenRanges.covers(tableTag), "reading mode keeps the grid")
        XCTAssertNotNil(fragments(view).compactMap(\.htmlFlow).first)

        view.mode = .source
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        XCTAssertFalse(view.hiddenRanges.covers(tableTag))
        XCTAssertTrue(fragments(view).allSatisfy { $0.htmlFlow == nil })
    }

    // MARK: - Fixtures

    private static let compactPortfolio = """
        <table><tr><th align="center" width="72"></th><th align="left">Project</th><th align="left">Builds on · Used by</th></tr>\
        <tr><td colspan="3"><b>Kernels</b></td></tr>\
        <tr><td align="center"><img src="assets/MANVI.svg" alt="MANVI" width="48"/></td>\
        <td><b><a href="https://github.com/bharathvbcr/tessl">tessl</a></b> · <a href="https://tessl.vbcr.dev/">tessl.vbcr.dev</a><br/>Metal kernels. A <code>matmul2d</code> engine.</td>\
        <td>Used by ojas</td></tr>\
        <tr><td align="center"><img src="https://img.shields.io/badge/-8B0000?style=flat-square&amp;logo=rust&amp;logoColor=white" alt="ojas" width="48"/></td>\
        <td><b><a href="https://github.com/bharathvbcr/sparsl">sparsl</a></b> · <a href="https://crates.io/crates/sparsl"><img src="https://img.shields.io/crates/v/sparsl?style=flat-square&color=8B0000&labelColor=4a0000&label=crates.io" alt="sparsl on crates.io"/></a><br/>Engines &amp; boundaries. A <code>Device</code> exists.</td>\
        <td>Lifted out of BINN</td></tr></table>
        """

    /// The same table the way a README writes it: a blank line between rows,
    /// which is where CommonMark ends an HTML block.
    private static let splitPortfolio = """
        <table>
        <tr><th align="center" width="72"></th><th align="left">Project</th><th align="left">Builds on · Used by</th></tr>

        <tr><td colspan="3"><b>Kernels</b></td></tr>

        <tr>
        <td align="center"><img src="assets/MANVI.svg" alt="MANVI" width="48"/></td>
        <td><b><a href="https://github.com/bharathvbcr/tessl">tessl</a></b> · <a href="https://tessl.vbcr.dev/">tessl.vbcr.dev</a><br/>Metal kernels. A <code>matmul2d</code> engine.</td>
        <td>Used by ojas</td>
        </tr>

        <tr>
        <td align="center"><img src="https://img.shields.io/badge/-8B0000?style=flat-square&amp;logo=rust&amp;logoColor=white" alt="ojas" width="48"/></td>
        <td><b><a href="https://github.com/bharathvbcr/sparsl">sparsl</a></b> · <a href="https://crates.io/crates/sparsl"><img src="https://img.shields.io/crates/v/sparsl?style=flat-square&color=8B0000&labelColor=4a0000&label=crates.io" alt="sparsl on crates.io"/></a><br/>Engines &amp; boundaries. A <code>Device</code> exists.</td>
        <td>Lifted out of BINN</td>
        </tr>

        </table>
        """

    private func splitRows(count: Int) -> String {
        var lines = ["<table>", ""]
        for index in 0..<count {
            lines.append("<tr><td>row\(index)</td></tr>")
            lines.append("")
        }
        lines.append("</table>")
        return lines.joined(separator: "\n")
    }

    private struct DrawnFlow {
        var blocks: [Int]
        var range: NSRange
        var plainText: String
    }

    private func flows(in source: String) -> [DrawnFlow] {
        let rendered = RenderedBlocks(document: ParsedDocument.parse(source), text: source as NSString)
        return rendered.entries.compactMap { entry in
            guard case .htmlFlow(let flow) = entry.content.kind else { return nil }
            return DrawnFlow(blocks: entry.blocks, range: entry.range, plainText: flow.plainText)
        }
    }

    private func hiddenRanges(in source: String) -> String {
        let text = source as NSString
        return flows(in: source).map { text.substring(with: $0.range) }.joined(separator: "\n")
    }

    private func assertOnlyMarkupOrWhitespace(
        _ range: NSRange, in source: String, context: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let text = source as NSString
        let parsed = ParsedDocument.parse(source)
        var markup = IndexSet()
        for block in parsed.blocks where block.kind == .htmlBlock && block.range.length > 0 {
            markup.insert(integersIn: block.range.location..<NSMaxRange(block.range))
        }
        for span in parsed.spans where span.kind == .inlineHTML && span.range.length > 0 {
            markup.insert(integersIn: span.range.location..<NSMaxRange(span.range))
        }
        for offset in range.location..<NSMaxRange(range) {
            let character = text.character(at: offset)
            let blank =
                character == 0x20 || character == 0x09 || character == 0x0A || character == 0x0D
            if blank || markup.contains(offset) { continue }
            XCTFail(
                "\(context) hid text at \(offset): "
                    + text.substring(with: NSRange(location: offset, length: 1)),
                file: file, line: line)
            return
        }
    }

    /// Runs in source order, with a line break as a newline. Images are skipped:
    /// their alt is spoken, not drawn as these characters.
    private func drawn(_ flow: HTMLFlow) -> String {
        var result = ""
        for item in flow.items {
            switch item {
            case .run(let run): result.append(run.text)
            case .lineBreak: result.append("\n")
            case .image: break
            }
        }
        return result
    }

    private struct PlacedIcon {
        var icon: CGRect
        var textMid: CGFloat
    }

    /// `valign` goes on the icon. The description is the tall cell, so it has
    /// no slack: an attribute there cannot move either cell.
    private func placedIcon(beside lines: String, valign: String?, directory: URL) throws -> PlacedIcon {
        let align = valign.map { " valign=\"\($0)\"" } ?? ""
        let markup = """
            <table><tr>\
            <td align="center"\(align)><img src="assets/mark.svg" alt="mark" width="48"/></td>\
            <td>\(lines)</td>\
            </tr></table>
            """
        let flow = try XCTUnwrap(HTMLFlow.parse(markup))
        let layout = HTMLFlowLayout.make(
            flow: flow, columnWidth: 640, directory: directory,
            theme: .standard, ink: .labelColor)
        var icon: CGRect?
        var baselines: [CGFloat] = []
        for piece in layout.pieces {
            switch piece {
            case .image(_, let rect): icon = rect
            case .text(_, let origin): baselines.append(origin.y)
            case .badge: break
            }
        }
        let mark = try XCTUnwrap(icon)
        let low = try XCTUnwrap(baselines.min())
        let high = try XCTUnwrap(baselines.max())
        return PlacedIcon(icon: mark, textMid: (low + high) / 2)
    }

    private func run(_ cell: HTMLFlow, text: String) throws -> HTMLFlow.Run {
        for item in cell.items {
            if case .run(let run) = item, run.text == text { return run }
        }
        XCTFail("no run \(text) in \(cell.plainText)")
        throw TestFailure()
    }

    private func run(_ cell: HTMLFlow, textContaining needle: String) throws -> HTMLFlow.Run {
        for item in cell.items {
            if case .run(let run) = item, run.text.contains(needle) { return run }
        }
        XCTFail("no run containing \(needle) in \(cell.plainText)")
        throw TestFailure()
    }

    private func image(_ cell: HTMLFlow) throws -> HTMLFlow.Image {
        for item in cell.items {
            if case .image(let image) = item { return image }
        }
        XCTFail("no image in \(cell.plainText)")
        throw TestFailure()
    }

    private struct TestFailure: Error {}

    private func directory() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevHTMLTable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func writeSVG(named name: String, to directory: URL) throws {
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">\
            <rect width="64" height="64" fill="#8B0000"/></svg>
            """
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(svg.utf8).write(to: url)
    }

    private func view(
        _ markdown: String, directory: URL, width: CGFloat = 640, height: CGFloat = 900
    ) -> MarkdownTextView {
        let view = MarkdownTextView.make()
        view.mode = .reading
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.documentDirectory = directory
        view.setMarkdown(markdown)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func fragments(_ view: MarkdownTextView) -> [MarkdownLayoutFragment] {
        guard let manager = view.textLayoutManager else { return [] }
        manager.ensureLayout(for: manager.documentRange)
        var found: [MarkdownLayoutFragment] = []
        manager.enumerateTextLayoutFragments(
            from: manager.documentRange.location, options: [.ensuresLayout]
        ) { fragment in
            if let fragment = fragment as? MarkdownLayoutFragment { found.append(fragment) }
            return true
        }
        return found
    }
}
