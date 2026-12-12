//
//  RenderedBlockTests.swift
//  MarkDevKitTests
//
//  Blocks that draw content in place of their source: diagrams, formulas, and
//  standalone images.
//
//  Three things have to hold at once, and each of them shipped broken:
//
//  1. **The content is drawn once.** TextKit lays out one fragment per line, so
//     a five-line mermaid fence is five fragments. Each one drawing the whole
//     block's diagram reserved five diagrams' worth of height and stacked five
//     copies down the page — a 300pt picture in 1500pt of column.
//  2. **The source and the rendering are never both on screen.** In source
//     mode, and with the caret inside the block, the diagram was still drawn
//     *under every line of its own source* — so the code was technically
//     visible and completely unusable. That is the bug this file was opened for.
//  3. **The source comes back.** It is the only way to edit a diagram, so
//     revealing the block has to restore the text and remove the picture, and
//     leaving it has to put the picture back.
//

import AppKit
import CoreText
import XCTest

@testable import MarkDevKit

@MainActor
final class RenderedBlockTests: XCTestCase {

    // MARK: - Harness

    private func view(
        _ markdown: String, mode: EditorMode = .reading, width: CGFloat = 520,
        height: CGFloat = 700
    ) -> MarkdownTextView {
        let view = MarkdownTextView.make()
        view.mode = mode
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.setMarkdown(markdown)
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        return view
    }

    /// Every custom fragment of `view`, in document order.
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

    /// The character range a fragment covers.
    private func range(of fragment: MarkdownLayoutFragment, in view: MarkdownTextView) -> NSRange {
        guard let manager = view.textLayoutManager,
            let element = fragment.rangeInElement as NSTextRange?
        else { return NSRange(location: NSNotFound, length: 0) }
        let start = manager.offset(from: manager.documentRange.location, to: element.location)
        let end = manager.offset(from: manager.documentRange.location, to: element.endLocation)
        return NSRange(location: start, length: max(0, end - start))
    }

    private func mermaid(bodyLines: Int) -> String {
        let body = (0..<bodyLines).map { "  N\($0) --> N\($0 + 1);" }.joined(separator: "\n")
        return "```mermaid\ngraph TD;\n\(body)\n```\n\nafter\n"
    }

    // MARK: - Drawn once

    func testADiagramIsDrawnOnceHoweverManyLinesItsSourceHas() {
        for lines in 1...6 {
            let view = view(mermaid(bodyLines: lines))
            let drawing = fragments(view).filter { $0.decoration.rendered != nil }
            XCTAssertEqual(
                drawing.count, 1,
                "a \(lines + 2)-line fence drew \(drawing.count) diagrams; TextKit makes one "
                    + "fragment per line and only the block's first piece may draw its content")
        }
    }

    func testAFormulaIsDrawnOnce() {
        let view = view("$$\n\\frac{a}{b}\n\\cdot c\n$$\n\nafter\n")
        XCTAssertEqual(fragments(view).filter { $0.decoration.rendered != nil }.count, 1)
    }

    func testFencedAndBracketedMathTypesetRatherThanSittingAsCode() {
        for source in [
            "```math\nE = mc^2\n```\n",
            "\\[E = mc^2\\]\n",
            "\\\\[E = mc^2\\\\]\n",
        ] {
            let view = view(source)
            let drawing = fragments(view).filter { $0.decoration.rendered != nil }
            XCTAssertEqual(drawing.count, 1, "\(source) should typeset once")
            XCTAssertEqual(drawing.first?.decoration.rendered?.kind, .math)
            XCTAssertTrue(
                fragments(view).allSatisfy {
                    if case .code = $0.decoration { return false }
                    return true
                },
                "\(source) must not draw as a code panel while collapsed")
        }
    }

    func testParenthesizedInlineMathTypesets() {
        let view = view("see \\(a + b\\) here\n")
        XCTAssertFalse(view.parsed.inlineMathSpans.isEmpty)
        let storage = view.textStorage
        for span in view.parsed.inlineMathSpans {
            XCTAssertNotNil(
                storage?.attribute(.inlineMathRun, at: span.range.location, effectiveRange: nil),
                "\\(a + b\\) should typeset, not sit as source")
        }
    }

    func testMarkdownEscapedParenMathTypesets() {
        let view = view("see \\\\(a + b\\\\) here\n")
        XCTAssertFalse(view.parsed.inlineMathSpans.isEmpty)
        let storage = view.textStorage
        for span in view.parsed.inlineMathSpans {
            XCTAssertNotNil(
                storage?.attribute(.inlineMathRun, at: span.range.location, effectiveRange: nil),
                "\\\\(a + b\\\\) should typeset, not sit as source")
        }
    }

    func testLivePreviewTypesetsMathWhenTheCaretIsElsewhere() {
        // setMarkdown parks the caret at the end, which would reveal the last
        // block as source. A leading paragraph is the ordinary reading pose.
        let view = view("Intro.\n\n```math\nE = mc^2\n```\n\nsee \\(a + b\\) here\n", mode: .livePreview)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)

        XCTAssertEqual(
            fragments(view).filter { $0.decoration.rendered?.kind == .math }.count, 1,
            "a fenced math block away from the caret must typeset in live preview")
        let span = view.parsed.inlineMathSpans.first
        XCTAssertNotNil(span)
        XCTAssertNotNil(
            view.textStorage?.attribute(
                .inlineMathRun, at: span!.range.location, effectiveRange: nil),
            "paren math away from the caret must typeset in live preview")
    }

    func testMathInsideInlineCodeDoesNotTypeset() {
        let view = view("use `\\(x\\)` in a shell\n")
        XCTAssertTrue(view.parsed.inlineMathSpans.isEmpty)
        XCTAssertTrue(view.renderedBlocks.entries.isEmpty)
    }

    func testARenderedBlockTakesTheHeightOfItsContentAndNoMore() throws {
        // The failure this replaces was arithmetic, not cosmetic: every line of
        // the fence grew its own frame by the diagram's full height, so the
        // paragraph after a five-line diagram started 1500pt down the page.
        for lines in 1...6 {
            let source = mermaid(bodyLines: lines)
            let view = view(source)
            let all = fragments(view)
            let entry = try XCTUnwrap(
                view.renderedBlocks.entries.first, "the fence should render as a diagram")
            let content = try XCTUnwrap(
                all.first(where: { $0.decoration.rendered != nil })?.renderedContent,
                "the diagram should have rendered")

            let occupied = all
                .filter { NSIntersectionRange(range(of: $0, in: view), entry.range).length > 0 }
                .reduce(0) { $0 + $1.layoutFragmentFrame.height }

            XCTAssertGreaterThanOrEqual(occupied, content.size.height)
            XCTAssertLessThanOrEqual(
                occupied, content.size.height + MarkdownLayoutFragment.Metrics.blockPadding * 2 + 4,
                "\(lines) body lines: the block occupies \(occupied)pt for a \(content.size.height)pt "
                    + "diagram — the source's own lines are collapsed and must cost nothing")
        }
    }

    func testAFailedDiagramExplainsItselfExactlyOnce() async throws {
        let view = view("```mermaid\nthis is not any kind of diagram\n```\n\nafter\n")
        await view.settleRasters()
        let explained = fragments(view).filter { $0.renderFailure != nil }
        XCTAssertEqual(
            explained.count, 1,
            "a fence that cannot render should say so once, not once per line")
        let failure = try XCTUnwrap(explained.first)
        let reason = try XCTUnwrap(failure.renderFailure?.reason)
        XCTAssertFalse(reason.isEmpty)
        XCTAssertFalse(
            reason.contains("invalidHeader("),
            "failure banner should format Mermaid errors in plain language, not raw Swift enum syntax")
        XCTAssertTrue(
            failure.offersSourceToggle && !failure.sourceToggleShowingSource,
            "a collapsed failed diagram in reading mode should offer a Show source chip")
    }

    func testLongFailureBannerWrapsAcrossMultipleLinesAndGrowsHeight() async throws {
        let font =
            CTFontCreateUIFontForLanguage(.smallSystem, 11, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, 11, nil)
        let shortText = "Diagram: Unsupported diagram type"
        let longText =
            "Diagram: Unrecognized diagram header: this diagram declaration is much longer than a "
            + "single narrow column can fit without wrapping across several lines of diagnostic text"

        let shortBanner = MarkdownLayoutFragment.measureFailureBanner(
            text: shortText, font: font, panelWidth: 260, reservedChipWidth: 76)
        let longBanner = MarkdownLayoutFragment.measureFailureBanner(
            text: longText, font: font, panelWidth: 260, reservedChipWidth: 76)

        XCTAssertGreaterThan(
            longBanner.lineCount, 1,
            "long failure text must wrap onto multiple lines rather than clipping on one line")
        XCTAssertGreaterThan(
            longBanner.panelHeight, shortBanner.panelHeight,
            "wrapped multi-line failure banner must grow taller than a single-line banner")

        // Also verify a live view with a narrow column wraps a long error cleanly.
        let narrow = view(
            "```mermaid\nthis is a deliberately long invalid mermaid header that cannot fit on a single narrow banner line\n```\n",
            mode: .reading,
            width: 240)
        await narrow.settleRasters()
        let failed = try XCTUnwrap(fragments(narrow).first { $0.renderFailure != nil })
        let panel = try XCTUnwrap(failed.failurePanelRect)
        XCTAssertGreaterThan(failed.failureLineCount, 1)
        XCTAssertGreaterThan(panel.height, MarkdownLayoutFragment.Metrics.minimumFailurePanelHeight)
    }

    func testMermaidErrorFormattingProducesPlainLanguageWithoutTruncation() {
        let headerError = RichContentRenderer.formatDiagramErrorDescription(
            #"MermaidError.invalidHeader("unknown directive on line 1")"#)
        XCTAssertEqual(headerError, "Unrecognized diagram header: unknown directive on line 1")

        let unsupported = RichContentRenderer.formatDiagramErrorDescription(
            #"unsupportedDiagramType("gantt")"#)
        XCTAssertEqual(unsupported, "Unsupported diagram type: gantt")

        let longDetail = String(repeating: "unexpected token in subgraph declaration ", count: 5)
        let formattedLong = RichContentRenderer.formatDiagramErrorDescription(
            "parseError(\"\(longDetail)\")")
        XCTAssertTrue(formattedLong.hasPrefix("Diagram syntax error: "))
        XCTAssertFalse(
            formattedLong.hasSuffix("…"),
            "plain-language Mermaid errors must not be truncated at 120 characters")
        XCTAssertGreaterThan(formattedLong.count, 120)
    }

    /// Wrapping removed the one-line truncation, not the need for a bound: an
    /// error that echoes a huge node label must not become a banner the
    /// height of the page.
    func testDiagramErrorBannerTextIsBoundedEvenWhenTheErrorEchoesHugeSource() {
        struct Echo: LocalizedError {
            let errorDescription: String?
        }
        let label = String(repeating: "a very long node label ", count: 250)
        let described = RichContentRenderer.describeDiagramError(
            Echo(errorDescription: "Unexpected token in \(label)"))
        XCTAssertLessThanOrEqual(
            described.count, RichContentRenderer.maxDiagramErrorLength + 1)
        XCTAssertTrue(described.hasSuffix("…"))
        XCTAssertTrue(described.hasPrefix("Unexpected token in a very long"))

        let short = RichContentRenderer.describeDiagramError(
            Echo(errorDescription: "Unexpected token"))
        XCTAssertEqual(short, "Unexpected token")
    }

    // MARK: - Source and rendering are never both on screen

    func testSourceModeShowsEveryLineOfADiagramAsCode() throws {
        let source = mermaid(bodyLines: 3)
        let view = view(source, mode: .source)

        XCTAssertTrue(
            view.hiddenRanges.ranges.isEmpty, "source mode collapses nothing at all")
        XCTAssertTrue(
            fragments(view).allSatisfy { $0.decoration.rendered == nil },
            "with the source on screen the diagram must not be drawn over it")

        // Every line of the fence is still a line: full height, in a panel.
        let storage = try XCTUnwrap(view.textStorage)
        let entry = try XCTUnwrap(view.renderedBlocks.entries.first)
        var panelled = 0
        for fragment in fragments(view)
        where NSIntersectionRange(range(of: fragment, in: view), entry.range).length > 0 {
            guard case .code(_, let language) = fragment.decoration else {
                return XCTFail("expected a code panel, got \(fragment.decoration)")
            }
            XCTAssertEqual(language, "mermaid")
            XCTAssertGreaterThan(
                fragment.layoutFragmentFrame.height, 8,
                "a visible line of source needs its height")
            panelled += 1
        }
        XCTAssertEqual(panelled, 6, "```mermaid, graph TD;, three body lines, and ```")

        // And it is set as code, which is what makes it readable as one.
        let body = (source as NSString).range(of: "graph TD;")
        let font = storage.attribute(.font, at: body.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font, EditorTheme.standard.monoFont)
    }

    func testSourceModeShowsAFormulaAndAnImageAsWritten() {
        let math = view("$$\nE = mc^2\n$$\n", mode: .source)
        XCTAssertTrue(fragments(math).allSatisfy { $0.decoration.rendered == nil })
        XCTAssertTrue(math.hiddenRanges.ranges.isEmpty)

        let image = view("![A plan](plan.png)\n", mode: .source)
        XCTAssertTrue(
            fragments(image).allSatisfy { $0.decoration.rendered == nil },
            "an image drawn under its own `![…](…)` shows the reader the same thing twice")
    }

    // MARK: - The source comes back, and the picture returns

    func testTheCaretRevealsADiagramsSourceAndLeavingItRestoresTheDiagram() throws {
        let source = mermaid(bodyLines: 2)
        let view = view(source, mode: .livePreview)
        let inside = (source as NSString).range(of: "graph TD;").location
        let outside = (source as NSString).range(of: "after").location

        view.setSelectedRange(NSRange(location: outside, length: 0))
        XCTAssertEqual(
            fragments(view).filter { $0.decoration.rendered != nil }.count, 1,
            "with the caret elsewhere the diagram is drawn")

        view.setSelectedRange(NSRange(location: inside, length: 0))
        let revealed = fragments(view)
        XCTAssertTrue(
            revealed.allSatisfy { $0.decoration.rendered == nil },
            "the caret is in the block, so its source is what must be on screen")
        XCTAssertFalse(
            view.hiddenRanges.covers(try XCTUnwrap(view.renderedBlocks.entries.first).range),
            "the source cannot be collapsed while it is being edited")

        view.setSelectedRange(NSRange(location: outside, length: 0))
        XCTAssertEqual(
            fragments(view).filter { $0.decoration.rendered != nil }.count, 1,
            "leaving the block must put the diagram back")
    }

    func testAnImageParagraphCollapsesAndComesBack() throws {
        let source = "![A plan](plan.png)\n\nafter\n"
        let view = view(source, mode: .livePreview)
        let outside = (source as NSString).range(of: "after").location

        view.setSelectedRange(NSRange(location: outside, length: 0))
        let entry = try XCTUnwrap(view.renderedBlocks.entries.first)
        XCTAssertTrue(
            view.hiddenRanges.covers(entry.range),
            "the `![…](…)` is replaced by the picture, so it collapses whole")
        XCTAssertEqual(fragments(view).filter { $0.decoration.rendered != nil }.count, 1)

        view.setSelectedRange(NSRange(location: 3, length: 0))
        XCTAssertFalse(view.hiddenRanges.covers(entry.range))
        XCTAssertTrue(fragments(view).allSatisfy { $0.decoration.rendered == nil })
    }

    func testEditingADiagramsSourceStillWorksThroughTheOrdinaryInputPath() {
        let source = mermaid(bodyLines: 1)
        let view = view(source, mode: .livePreview)
        let inside = (source as NSString).range(of: "graph TD;")
        view.setSelectedRange(NSRange(location: NSMaxRange(inside), length: 0))
        view.insertText("\n  A --> B;", replacementRange: view.selectedRange())

        XCTAssertTrue(
            view.markdown.contains("graph TD;\n  A --> B;"),
            "typing into a revealed diagram edits the document, not a copy of it: "
                + view.markdown.debugDescription)
        XCTAssertTrue(
            fragments(view).allSatisfy { $0.decoration.rendered == nil },
            "the caret is still in the block, so the source stays on screen")
    }

    func testClickingACollapsedDiagramLandsInsideIt() async throws {
        // The strip and the picture are the only thing on screen for a
        // collapsed block, so a click on them is the *only* way back to the
        // source. If it resolved to the paragraph below, a diagram would be
        // uneditable by pointer.
        let source = mermaid(bodyLines: 3)
        let view = view(source, mode: .livePreview)
        view.setSelectedRange(NSRange(location: (source as NSString).range(of: "after").location, length: 0))
        await view.settleRasters()

        let drawing = try XCTUnwrap(fragments(view).first { $0.decoration.rendered != nil })
        let entry = try XCTUnwrap(view.renderedBlocks.entries.first)
        let frame = drawing.layoutFragmentFrame
        let content = try XCTUnwrap(drawing.renderedContentRect).offsetBy(
            dx: frame.minX + view.textContainerOrigin.x,
            dy: frame.minY + view.textContainerOrigin.y)
        let points = [
            CGPoint(x: content.minX + 1, y: content.minY + 1),
            CGPoint(x: content.midX, y: content.midY),
            CGPoint(x: content.maxX - 1, y: content.minY + 1),
            CGPoint(x: content.minX + 1, y: content.maxY - 1),
            CGPoint(x: content.maxX - 1, y: content.maxY - 1),
        ]

        for point in points {
            let offset = view.characterIndexForInsertion(at: point)
            XCTAssertTrue(
                NSLocationInRange(offset, entry.range) || offset == NSMaxRange(entry.range),
                "a click at \(point) in the diagram resolved to \(offset), outside the block "
                    + "\(entry.range) it was drawn for")
        }
    }

    // MARK: - Preview, which is the same engine

    func testTheReadOnlyPreviewAlsoDrawsOneDiagram() {
        let controller = MarkdownPreviewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 520, height: 700)
        controller.show(mermaid(bodyLines: 4), directory: nil)

        guard let text = controller.view.documentView as? MarkdownTextView else {
            return XCTFail("the preview should host a MarkdownTextView")
        }
        XCTAssertEqual(
            fragments(text).filter { $0.decoration.rendered != nil }.count, 1,
            "Quick Look and the hold-Space peek go through this same path")
    }

    // MARK: - Nested combinations

    func testAMermaidFenceInsideACalloutStillDrawsADiagram() {
        let view = view(
            "> [!NOTE]\n> ```mermaid\n> graph TD;\n> A-->B;\n> ```\n")
        XCTAssertEqual(
            fragments(view).filter { $0.renderedContent != nil }.count, 1,
            "a diagram inside a callout is still a diagram")
    }

    func testMathInsideAListStillTypesets() {
        let view = view("- item\n\n  $$\n  x^2\n  $$\n")
        XCTAssertEqual(
            fragments(view).filter { $0.renderedContent != nil }.count, 1,
            "a formula under a bullet is still a formula")
    }

    func testMathInsideACalloutStillTypesets() {
        let view = view("> [!NOTE]\n> $$\n> x^2\n> $$\n")
        XCTAssertEqual(
            fragments(view).filter { $0.renderedContent != nil }.count, 1,
            "a formula inside a callout must strip the `> ` prefixes before typesetting")
    }

    func testAnImageInsideACalloutIsStillAPicture() {
        let source = "> [!NOTE]\n> ![plan](plan.png)\n"
        let parsed = ParsedDocument.parse(source)
        let rendered = RenderedBlocks(document: parsed, text: source as NSString)
        let entry = rendered.entries.first { entry in
            if case .image = entry.content.kind { return true }
            return false
        }
        XCTAssertNotNil(entry, "a standalone image under a callout is still a picture")
        XCTAssertEqual(entry?.content.source, "plan.png")
    }

    func testATableInsideACalloutStillDrawsAGrid() {
        // Park the caret on a leading paragraph so the table stays collapsed;
        // TextKit also needs a display pass before `tableRow` is reliably set.
        let view = view(
            "Intro.\n\n> [!TIP]\n>\n> | a | b |\n> |---|---|\n> | 1 | 2 |\n")
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.layoutSubtreeIfNeeded()
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        let rows = fragments(view).filter {
            if case .tableRow = $0.decoration { return true }
            return false
        }
        XCTAssertFalse(rows.isEmpty, "a table inside a callout is still a grid")
        XCTAssertFalse(
            rows.filter { $0.tableRow != nil }.isEmpty,
            "the collapsed rows must resolve a grid, or they render as a blank band")
    }

    func testAnXyChartMermaidFenceDrawsADiagram() {
        let view = view(
            "```mermaid\nxychart-beta\n  y-axis 0 --> 100\n  bar [10, 40, 90]\n```\n")
        XCTAssertGreaterThan(
            fragments(view).filter { $0.renderedContent != nil }.count, 0,
            "an xy-chart is a native-supported type and must draw, not sit as code")
    }

    func testUnsupportedMermaidExplainsRatherThanBlanking() async throws {
        let source = "```mermaid\ngantt\n    title A gantt\n```\n"
        let view = view(source)
        await view.settleRasters()
        let failures = fragments(view).compactMap(\.renderFailure)
        XCTAssertFalse(
            failures.isEmpty,
            "a mermaid type the native renderer cannot draw must fail visibly")
        XCTAssertTrue(
            fragments(view).allSatisfy { $0.renderedContent == nil || $0.renderFailure != nil },
            "an unsupported diagram must not paint an empty picture")
        let failed = try XCTUnwrap(fragments(view).first { $0.renderFailure != nil })
        XCTAssertTrue(failed.offersSourceToggle)
        XCTAssertFalse(failed.sourceToggleShowingSource)
    }

    func testClickingShowAndHideSourceTogglesFailedDiagramInReadingModeWithoutMutatingText() async throws {
        let source = "```mermaid\ngantt\n    title A gantt\n```\n\nafter\n"
        let view = view(source, mode: .reading)
        view.layoutSubtreeIfNeeded()
        await view.settleRasters()

        // Initially collapsed to the wrapped error banner with a Show source chip.
        let collapsed = try XCTUnwrap(fragments(view).first { $0.renderFailure != nil })
        let showChip = try XCTUnwrap(
            collapsed.controlRects.first { $0.control == .toggleSource }?.rect,
            "failed diagram banner must expose a toggleSource chip")
        let showPoint = CGPoint(
            x: showChip.midX + collapsed.layoutFragmentFrame.minX + view.textContainerOrigin.x,
            y: showChip.midY + collapsed.layoutFragmentFrame.minY + view.textContainerOrigin.y)

        XCTAssertTrue(view.handleControlClick(at: showPoint))
        XCTAssertEqual(view.markdown, source, "toggling source must never mutate the document")
        XCTAssertEqual(view.toggledFailedBlocks.count, 1)

        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        view.layoutSubtreeIfNeeded()

        // Now expanded as a native .code panel with a Hide source chip.
        XCTAssertTrue(
            fragments(view).allSatisfy { $0.renderFailure == nil },
            "expanded failed diagram should render as its native code panel, not a failure banner")
        let expandedHead = try XCTUnwrap(
            fragments(view).first { $0.offersSourceToggle && $0.sourceToggleShowingSource },
            "expanded failed diagram code panel must offer a Hide source chip")
        if case .code = expandedHead.decoration {
            // Expected native code panel decoration.
        } else {
            XCTFail("expected .code decoration when toggled open, got \(expandedHead.decoration)")
        }

        let hideChip = try XCTUnwrap(
            expandedHead.controlRects.first { $0.control == .toggleSource }?.rect)
        let hidePoint = CGPoint(
            x: hideChip.midX + expandedHead.layoutFragmentFrame.minX + view.textContainerOrigin.x,
            y: hideChip.midY + expandedHead.layoutFragmentFrame.minY + view.textContainerOrigin.y)

        XCTAssertTrue(view.handleControlClick(at: hidePoint))
        XCTAssertEqual(view.markdown, source, "hiding source must never mutate the document")
        XCTAssertTrue(view.toggledFailedBlocks.isEmpty)

        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        await view.settleRasters()
        XCTAssertEqual(
            fragments(view).filter { $0.renderFailure != nil }.count, 1,
            "clicking Hide source must collapse the block back to its wrapped failure banner")
    }

    func testFailedBlockTogglesOnlyAffectToggledBlocksNotSuccessfulDiagrams() throws {
        let source = """
            ```mermaid
            graph TD;
            A-->B;
            ```

            ```mermaid
            gantt
                title A gantt
            ```
            """
        let parsed = ParsedDocument.parse(source)
        let rendered = RenderedBlocks(document: parsed, text: source as NSString)
        XCTAssertEqual(rendered.entries.count, 2)

        let good = rendered.entries[0]
        let broken = rendered.entries[1]
        let hidden = HiddenRanges(
            document: parsed,
            selection: NSRange(location: 0, length: 0),
            mode: .reading,
            rendered: rendered,
            text: source as NSString,
            failedBlockToggles: [broken.range.location])

        XCTAssertTrue(
            hidden.covers(good.range),
            "successfully rendered diagrams must remain collapsed when another block is toggled")
        XCTAssertFalse(
            hidden.covers(broken.range),
            "the toggled failed block must be excluded from collapsed ranges")
    }

    // MARK: - The index itself

    func testEntriesAreAscendingAndDisjoint() {
        let source = """
            ![one](a.png)

            ```mermaid
            graph TD;
            A-->B;
            ```

            $$
            x^2
            $$

            ![two](b.png)

            ```swift
            let x = 1
            ```
            """
        let parsed = ParsedDocument.parse(source)
        let rendered = RenderedBlocks(document: parsed, text: source as NSString)
        XCTAssertEqual(rendered.entries.count, 4, "two images, a diagram, and a formula")

        for (previous, next) in zip(rendered.entries, rendered.entries.dropFirst()) {
            XCTAssertLessThanOrEqual(
                NSMaxRange(previous.range), next.range.location,
                "entries must be ascending and disjoint for the binary search to hold")
        }
    }

    func testEntryLookupAgreesWithAFullScan() {
        // The binary search has to answer exactly what a scan would, including
        // for a fragment that begins before the block it holds — a fence
        // indented into a list item does.
        let source = """
            - item

              ```mermaid
              graph TD;
              A-->B;
              ```

            text

            $$
            E = mc^2
            $$

            ![p](p.png)

            trailing
            """
        let parsed = ParsedDocument.parse(source)
        let text = source as NSString
        let rendered = RenderedBlocks(document: parsed, text: text)
        XCTAssertFalse(rendered.entries.isEmpty)

        for location in 0...text.length {
            for length in [0, 1, 5] where location + length <= text.length {
                let probe = NSRange(location: location, length: length)
                let expected = rendered.entries.first {
                    NSIntersectionRange($0.range, probe).length > 0
                        || NSLocationInRange(probe.location, $0.range)
                }
                XCTAssertEqual(
                    rendered.entry(overlapping: probe)?.range, expected?.range,
                    "lookup disagreed with a scan at \(probe)")
            }
        }
    }

    func testAnEmptyRenderableBlockKeepsItsSource() {
        // Nothing can be drawn in its place, so hiding it would be a fence that
        // simply vanished. Both of these produce no entry at all, and the
        // collapse follows the entries.
        for source in ["```mermaid\n```\n", "$$\n$$\n", "```mermaid\n\n\n```\n"] {
            let parsed = ParsedDocument.parse(source)
            let rendered = RenderedBlocks(document: parsed, text: source as NSString)
            XCTAssertTrue(
                rendered.entries.isEmpty, "\(source.debugDescription) has nothing to render")

            let view = view(source)
            XCTAssertTrue(
                fragments(view).allSatisfy { $0.decoration.rendered == nil },
                "\(source.debugDescription) drew content it does not have")
            for fragment in fragments(view) where fragment.decoration != .none {
                guard case .code = fragment.decoration else {
                    return XCTFail("expected an empty fence to draw as code")
                }
            }
        }
    }

    // MARK: - The HTML spelling of a picture

    func testAStandaloneImgTagIsAPicture() throws {
        // Markdown cannot say how wide a picture should be, so a note that
        // needs to say it writes the tag. Rendered as its own source, that is
        // the author's markup shown to a reader who wanted the mark.
        let source = """
            intro

            <img src="assets/mark.svg" alt="The mark" width="72">

            after
            """
        let parsed = ParsedDocument.parse(source)
        let rendered = RenderedBlocks(document: parsed, text: source as NSString)

        let entry = try XCTUnwrap(rendered.entries.first, "the tag should render as a picture")
        XCTAssertEqual(rendered.entries.count, 1)
        XCTAssertEqual(entry.content.source, "assets/mark.svg")
        XCTAssertEqual(entry.content.width, 72)
        guard case .image(let alt) = entry.content.kind else {
            return XCTFail("expected an image")
        }
        XCTAssertEqual(alt, "The mark")
        XCTAssertEqual(
            (source as NSString).substring(with: entry.range)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            #"<img src="assets/mark.svg" alt="The mark" width="72">"#,
            "the range that collapses has to be the tag and nothing else")
    }

    func testAnImgTagCollapsesAndComesBackLikeAnyOtherPicture() throws {
        let source = "<img src=\"mark.svg\" alt=\"m\">\n\nafter\n"
        let view = view(source, mode: .livePreview)
        let outside = (source as NSString).range(of: "after").location

        view.setSelectedRange(NSRange(location: outside, length: 0))
        let entry = try XCTUnwrap(view.renderedBlocks.entries.first)
        XCTAssertTrue(
            view.hiddenRanges.covers(entry.range),
            "the tag is replaced by the picture, so it collapses whole")
        XCTAssertEqual(fragments(view).filter { $0.decoration.rendered != nil }.count, 1)

        view.setSelectedRange(NSRange(location: 3, length: 0))
        XCTAssertFalse(
            view.hiddenRanges.covers(entry.range),
            "the markup has to come back to be edited")
        XCTAssertTrue(fragments(view).allSatisfy { $0.decoration.rendered == nil })
    }

    func testAnImgTagUnderABulletIsAPictureToo() throws {
        // Not because it becomes inline HTML — which is what this said, and
        // measuring the core says otherwise: a lone tag on its own line is an
        // *html block* under a bullet exactly as it is at the top level, and
        // inside a blockquote and a footnote definition too. It reaches this
        // code by the same path as any other html block; what is asserted is
        // that a container does not lose it.
        let source = "- <img src=\"mark.svg\">\n"
        let parsed = ParsedDocument.parse(source)
        let rendered = RenderedBlocks(document: parsed, text: source as NSString)
        XCTAssertEqual(try XCTUnwrap(rendered.entries.first).content.source, "mark.svg")
    }

    func testHTMLThatIsNotOnePictureKeepsItsSource() {
        // Everything here is markup the editor cannot draw. Rendering any of
        // it as a picture would hide text the reader wrote.
        //
        // `<div>hello</div>` is no longer in this list: a centred (or plain)
        // paragraph of README HTML is a fragment we *can* draw. Two `<img>`
        // tags with no wrapper are a *paragraph* of inline HTML, not an HTML
        // block, and still keep their source — a paragraph holding two
        // pictures is a paragraph.
        for markup in [
            #"<img src="a.svg"><img src="b.svg">"#,
            #"see <img src="a.svg"> here"#,
            "<img>",
            #"<img alt="no source">"#,
            "<video src=\"a.mp4\"></video>",
            "<script>alert(1)</script>",
            // A `<br>` cannot be drawn, only inserted, and collapsed syntax
            // shrinks rather than being replaced — so there is nothing to put
            // in its place and it keeps its source, `clear` and all.
            #"<br clear="left">"#,
            #"text<br clear="left">more"#,
        ] {
            let source = "before\n\n\(markup)\n\nafter\n"
            let parsed = ParsedDocument.parse(source)
            let rendered = RenderedBlocks(document: parsed, text: source as NSString)
            XCTAssertTrue(
                rendered.entries.isEmpty,
                "\(markup.debugDescription) is markup, not a picture")
        }
    }

    func testHTMLTableIsRenderedAsBlock() {
        let source = "before\n\n<table><tr><td>x</td></tr></table>\n\nafter\n"
        let parsed = ParsedDocument.parse(source)
        let rendered = RenderedBlocks(document: parsed, text: source as NSString)
        XCTAssertEqual(rendered.entries.count, 1)
        if case .htmlFlow = rendered.entries.first?.content.kind {
            // expected
        } else {
            XCTFail("expected htmlFlow, got \(String(describing: rendered.entries.first?.content.kind))")
        }
    }

    func testBothSpellingsOfAPictureCanShareADocument() {
        let source = """
            ![a](a.png)

            <img src="b.svg" width="120">

            ```mermaid
            graph TD;
            A-->B;
            ```
            """
        let parsed = ParsedDocument.parse(source)
        let rendered = RenderedBlocks(document: parsed, text: source as NSString)
        XCTAssertEqual(rendered.entries.count, 3)
        XCTAssertEqual(rendered.entries.map(\.content.width), [nil, 120, nil])

        for (previous, next) in zip(rendered.entries, rendered.entries.dropFirst()) {
            XCTAssertLessThanOrEqual(
                NSMaxRange(previous.range), next.range.location,
                "entries must stay ascending and disjoint")
        }
    }

    func testNoTextMeansNoRenderedBlocks() {
        let parsed = ParsedDocument.parse("```mermaid\ngraph TD;\nA-->B;\n```\n")
        XCTAssertTrue(RenderedBlocks(document: parsed, text: nil).entries.isEmpty)
        XCTAssertTrue(RenderedBlocks(document: .empty, text: "" as NSString).entries.isEmpty)
        XCTAssertTrue(RenderedBlocks.none.entries.isEmpty)
        XCTAssertNil(RenderedBlocks.none.entry(overlapping: NSRange(location: 0, length: 1)))
    }

    // MARK: - Stress

    /// The three invariants, checked against whatever state a view is in.
    ///
    /// Returns a description of the first violation, so a stress loop can name
    /// the step that broke it rather than merely failing somewhere.
    private func violation(in view: MarkdownTextView) -> String? {
        let hidden = view.hiddenRanges
        let rendered = view.renderedBlocks
        var drawn: [Int: Int] = [:]

        for fragment in fragments(view) {
            let range = range(of: fragment, in: view)
            guard let content = fragment.decoration.rendered else { continue }
            guard let entry = rendered.entry(overlapping: range) else {
                return "a fragment at \(range) draws content belonging to no block"
            }
            if content != entry.content {
                return "the fragment at \(range) draws another block's content"
            }
            if !hidden.covers(entry.range) {
                return "content drawn for \(entry.range) while its source is visible"
            }
            drawn[entry.block, default: 0] += 1
        }
        if let (block, count) = drawn.first(where: { $0.value != 1 }) {
            return "block \(block) drew its content \(count) times"
        }
        // A rendered block whose source has gone must have something drawn in
        // its place: a picture, or an explanation of why there is none.
        for entry in rendered.entries where hidden.covers(entry.range) {
            let pieces = fragments(view).filter {
                NSIntersectionRange(range(of: $0, in: view), entry.range).length > 0
            }
            guard pieces.contains(where: {
                $0.renderedContent != nil || $0.renderFailure != nil
            }) else {
                return "\(entry.range) is collapsed with nothing drawn in its place"
            }
        }
        return nil
    }

    func testEditingInAndAroundDiagramsHoldsTheInvariants() {
        // Splices that repeatedly break and re-form fences, so a block is a
        // diagram, then a code block, then a paragraph, then a diagram again —
        // which is where the collapse and the drawing get a chance to disagree.
        let atoms = [
            "```mermaid\ngraph TD;\nA-->B;\n```\n", "```mermaid\n", "```\n", "graph LR;\n",
            "$$\nx^2\n$$\n", "$$\n", "![p](p.png)\n", "text\n", "\n", "- item\n",
            "> quote\n", "```swift\nlet x = 1\n```\n", "C-->D;\n", "!",
        ]

        for seed in (300...340) as ClosedRange<UInt64> {
            var rng = SeededGenerator(seed: seed)
            let start = (0..<8).map { _ in atoms.randomElement(using: &rng)! }.joined()
            let view = view(start, mode: .livePreview)

            for step in 0..<40 {
                let length = (view.markdown as NSString).length
                let from = length == 0 ? 0 : Int.random(in: 0...length, using: &rng)
                let run = length == 0 ? 0 : Int.random(in: 0...min(12, length - from), using: &rng)
                let target = (view.markdown as NSString).rangeOfComposedCharacterSequences(
                    for: NSRange(location: from, length: run))
                view.setSelectedRange(target)
                view.insertText(atoms.randomElement(using: &rng)!, replacementRange: view.selectedRange())

                // And move the caret somewhere else, since reveal follows it.
                let now = (view.markdown as NSString).length
                view.setSelectedRange(
                    NSRange(location: now == 0 ? 0 : Int.random(in: 0...now, using: &rng), length: 0))

                if let problem = violation(in: view) {
                    return XCTFail("seed \(seed) step \(step): \(problem)")
                }
            }
        }
    }

    func testTheCaretWalksThroughEveryOffsetOfADiagramDocument() {
        let source = """
            ![p](p.png)

            ```mermaid
            graph TD;
            A-->B;
            ```

            $$
            E = mc^2
            $$

            ```mermaid
            nonsense that cannot render
            ```

            tail
            """
        let view = view(source, mode: .livePreview)
        let length = (source as NSString).length

        for offset in 0...length {
            view.setSelectedRange(NSRange(location: offset, length: 0))
            if let problem = violation(in: view) {
                return XCTFail("caret \(offset): \(problem)")
            }
            XCTAssertEqual(view.markdown, source, "caret \(offset) changed the document")
        }
    }

    func testEveryWidthAndModeHoldsTheInvariants() {
        let source = "```mermaid\ngraph TD;\nA-->B;\nB-->C;\n```\n\n![p](p.png)\n\n$$\nx^2\n$$\n"
        for width in [140.0, 260.0, 520.0, 1400.0] as [CGFloat] {
            for mode in EditorMode.allCases {
                let view = view(source, mode: mode, width: width)
                if let problem = violation(in: view) {
                    return XCTFail("width \(width) mode \(mode): \(problem)")
                }
            }
        }
    }

    func testCollapsedRangesFollowTheRevealSet() {
        let source = "```mermaid\ngraph TD;\nA-->B;\n```\n"
        let parsed = ParsedDocument.parse(source)
        let rendered = RenderedBlocks(document: parsed, text: source as NSString)
        let entry = rendered.entries.first

        XCTAssertEqual(rendered.collapsedRanges(revealed: []).count, 1)
        XCTAssertTrue(
            rendered.collapsedRanges(revealed: [entry?.block ?? -1]).isEmpty,
            "a revealed block shows its source")
    }
}
