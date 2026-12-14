//
//  BlockLayoutTests.swift
//  MarkDevKitTests
//
//  How a block is laid out, as opposed to what it is: the panel a fence sits
//  in, the leading between its lines, and the glyphs drawn in place of the
//  syntax live preview collapses.
//

import AppKit
import XCTest

@testable import MarkDevKit

@MainActor
final class BlockLayoutTests: XCTestCase {
    private func makeView(_ markdown: String, mode: EditorMode = .reading) -> MarkdownTextView {
        let view = MarkdownTextView.make()
        view.mode = mode
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 600)
        view.setMarkdown(markdown)
        return view
    }

    private func style(_ view: MarkdownTextView, at offset: Int) -> NSParagraphStyle? {
        view.textStorage?.attribute(.paragraphStyle, at: offset, effectiveRange: nil)
            as? NSParagraphStyle
    }

    /// The paragraph style TextKit will actually use for the line holding
    /// `substring` — the one on the line's *first* character, which is the
    /// only one a line is laid out from.
    private func lineStyle(_ view: MarkdownTextView, containing substring: String)
        -> NSParagraphStyle?
    {
        let text = view.markdown as NSString
        let found = text.range(of: substring)
        guard found.location != NSNotFound else { return nil }
        let line = text.lineRange(for: NSRange(location: found.location, length: 0))
        return style(view, at: line.location)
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

    // MARK: - The panel

    func testCodeIsSetInAPanelRatherThanTintedCharacterByCharacter() {
        // The panel is the fragment's job, and it reaches the text container's
        // edge. A character background stops where each line's text does, so
        // painting both stacks a ragged second tint on top of the panel.
        let view = makeView("```swift\nlet x = 1\nlet somewhatLonger = 2\n```\n")
        let storage = view.textStorage!
        var tinted = 0
        storage.enumerateAttribute(
            .backgroundColor, in: NSRange(location: 0, length: storage.length)
        ) { value, _, _ in
            if value != nil { tinted += 1 }
        }
        XCTAssertEqual(tinted, 0, "a fenced block must not paint its own character background")
    }

    func testCodeLinesSitTighterThanProseAndInsideThePanel() throws {
        let view = makeView("Prose here.\n\n```swift\nlet x = 1\n```\n")
        let code = try XCTUnwrap(lineStyle(view, containing: "let x = 1"))
        let prose = try XCTUnwrap(lineStyle(view, containing: "Prose here."))

        XCTAssertLessThan(
            code.lineSpacing, prose.lineSpacing,
            "a listing is read as one block; body leading makes a short fence a page long")
        XCTAssertEqual(code.headIndent, MarkdownLayoutFragment.Metrics.panelInset)
        XCTAssertEqual(
            code.tailIndent, -MarkdownLayoutFragment.Metrics.panelInset,
            "a long line has to wrap inside the panel, not against its edge")
    }

    func testAHardWrappedParagraphIsNotDoubleSpaced() throws {
        // `NSParagraphStyle` ends a paragraph at every newline, and Markdown
        // paragraphs are routinely hard-wrapped. Spacing applied per line put
        // a 12pt gap in the middle of one sentence.
        let view = makeView("One sentence broken\nacross two lines.\n\nA second paragraph.\n")
        let first = try XCTUnwrap(lineStyle(view, containing: "One sentence"))
        XCTAssertEqual(
            first.paragraphSpacing, 0,
            "the gap belongs to the end of a block, not to every line break")
    }

    func testACollapsedFenceLineTakesNoHeight() throws {
        // Collapsing a marker shrinks its characters; the line they sat on
        // still carries a full-size newline, which left a blank line of code
        // at the top and bottom of every panel.
        let view = makeView("```swift\nlet x = 1\n```\n")
        let text = view.markdown as NSString
        let fence = text.range(of: "```swift\n")

        for offset in fence.location..<NSMaxRange(fence) {
            let font = view.textStorage?.attribute(.font, at: offset, effectiveRange: nil) as? NSFont
            XCTAssertEqual(
                font?.pointSize, EditorTheme.hiddenMarkerFontSize,
                "the whole fence line collapses, its newline included (offset \(offset))")
        }
    }

    func testARevealedFenceLineKeepsItsHeight() throws {
        // The bargain live preview makes everywhere: the syntax comes back to
        // be edited, and it has to be legible when it does.
        let source = "```swift\nlet x = 1\n```\n"
        let view = makeView(source, mode: .livePreview)
        view.setSelectedRange((source as NSString).range(of: "let x = 1"))

        let font = view.textStorage?.attribute(
            .font, at: (view.markdown as NSString).range(of: "```swift").location,
            effectiveRange: nil) as? NSFont
        XCTAssertEqual(font?.pointSize, EditorTheme.standard.monoFont.pointSize)
    }

    func testAPanelNeverPaintsIntoTheLineAboveIt() throws {
        // TextKit counts `topMargin` inside the frame it hands over, so a
        // panel drawn from `-topMargin` reaches up into the previous line.
        let view = makeView("Intro line.\n\n```swift\nlet x = 1\n```\n")
        let panels = fragments(view).filter { $0.decoration.hasBackground }
        XCTAssertFalse(panels.isEmpty)
        for fragment in panels {
            XCTAssertEqual(
                fragment.decorationRect.minY, 0,
                "a panel paints its own frame, not the one before it")
            XCTAssertEqual(
                fragment.decorationRect.height, fragment.layoutFragmentFrame.height,
                "and all of its own frame, margins included")
        }
    }

    // MARK: - Stand-ins for collapsed syntax

    func testAListItemDrawsABulletWhileItsMarkerIsCollapsed() throws {
        let view = makeView("- first\n- second\n")
        let markers = fragments(view).compactMap(\.listMarker)
        XCTAssertEqual(markers, ["•", "•"], "a hidden `- ` has to leave something behind")
    }

    func testNestedItemsGetTheirOwnBulletAndTheirOwnIndent() throws {
        // Paragraph attributes are read from a line's first character, and a
        // nested item's parsed range starts *after* the spaces that indent it
        // — so every nested list used to come out one level short.
        let view = makeView("- top\n  - nested\n    - deeper\n")
        let markers = fragments(view).compactMap(\.listMarker)
        XCTAssertEqual(markers, ["•", "◦", "▪"])

        let top = try XCTUnwrap(lineStyle(view, containing: "top"))
        let nested = try XCTUnwrap(lineStyle(view, containing: "nested"))
        let deeper = try XCTUnwrap(lineStyle(view, containing: "deeper"))
        XCTAssertGreaterThan(nested.headIndent, top.headIndent)
        XCTAssertGreaterThan(deeper.headIndent, nested.headIndent)
    }

    func testAnOrderedItemKeepsTheNumberTheAuthorWrote() throws {
        let view = makeView("1. first\n2. second\n7. seventh\n")
        XCTAssertEqual(fragments(view).compactMap(\.listMarker), ["1.", "2.", "7."])
    }

    func testAnOrderedItemWrittenWithAParenKeepsThatNumber() throws {
        let view = makeView("1) first\n2) second\n")
        XCTAssertEqual(fragments(view).compactMap(\.listMarker), ["1)", "2)"])
    }

    // MARK: - Lists that sit inside a container

    /// A list inside a quote drew no bullet at all.
    ///
    /// The marker was read from the start of the *line*, and inside a quote
    /// the line starts `> `. The first character seen was therefore `>`, which
    /// is not a list marker, so nothing was drawn — while the `- ` stayed
    /// hidden. That is the exact outcome
    /// `RevealPolicy.markersRequiringReplacement` exists to forbid: a list
    /// rendered as a stack of indented sentences. It is read off the *item's*
    /// own start now, which the parser places after any container prefix.
    func testAListInsideAQuoteStillDrawsItsBullets() throws {
        let view = makeView("> An ordinary block quote\n> - containing a list\n> - with two items\n")
        XCTAssertEqual(fragments(view).compactMap(\.listMarker), ["•", "•"])
    }

    func testAListInsideACalloutStillDrawsItsBullets() throws {
        let view = makeView("> [!NOTE]\n> - one\n> - two\n")
        XCTAssertEqual(fragments(view).compactMap(\.listMarker), ["•", "•"])
    }

    /// The glyph follows how many *lists* deep an item is, not how many blocks.
    ///
    /// `depth` counts every ancestor, and a quote is one of them — so a
    /// first-level list inside a quote asked for the second-level glyph and a
    /// reader saw `◦` where every other first-level list shows `•`.
    /// A task inside a callout gets a checkbox and *not* also a bullet.
    ///
    /// `BlockDecoration` resolves task items before the innermost-block
    /// search, so one inside a callout arrives as `.task` rather than
    /// `.callout` and never reaches the bullet branch. Two stand-ins for one
    /// item would be a second marker where the author wrote one.
    func testATaskInsideACalloutDrawsOnlyItsCheckbox() throws {
        let view = makeView("> [!NOTE]\n> - [ ] todo\n> - [x] done\n")
        XCTAssertEqual(fragments(view).compactMap(\.listMarker), [])
        XCTAssertEqual(
            fragments(view).compactMap(\.decoration.taskChecked), [false, true],
            "the checkbox is the stand-in, and it must still be drawn")
    }

    func testAQuotedListStartsAtTheFirstLevelGlyphNotTheSecond() throws {
        let plain = makeView("- one\n  - two\n")
        let quoted = makeView("> - one\n>   - two\n")

        XCTAssertEqual(fragments(plain).compactMap(\.listMarker), ["•", "◦"])
        XCTAssertEqual(
            fragments(quoted).compactMap(\.listMarker), ["•", "◦"],
            "a quote is not a list level; it must not shift the bullet")
    }

    func testAQuotedOrderedListKeepsTheNumbersTheAuthorWrote() throws {
        let view = makeView("> 1. first\n> 2. second\n")
        XCTAssertEqual(fragments(view).compactMap(\.listMarker), ["1.", "2."])
    }

    /// A quoted paragraph is not a list, and must not sprout a bullet.
    func testAPlainQuotedParagraphDrawsNoBullet() throws {
        let view = makeView("> just prose\n> across two lines\n")
        XCTAssertEqual(fragments(view).compactMap(\.listMarker), [])
    }

    /// A list nested inside a list item, which is the case that already worked
    /// — pinned so the level rewrite cannot regress it.
    func testAListInsideAListItemKeepsSteppingItsGlyph() throws {
        let view = makeView("- outer\n\n  - inner\n")
        XCTAssertEqual(fragments(view).compactMap(\.listMarker), ["•", "◦"])
    }

    func testADefinitionIsIndentedUnderItsTerm() throws {
        let view = makeView("Term\n: A longer definition of the term\n")
        let term = try XCTUnwrap(lineStyle(view, containing: "Term"))
        let definition = try XCTUnwrap(lineStyle(view, containing: "A longer definition"))
        XCTAssertGreaterThan(
            definition.headIndent, term.headIndent,
            "a definition sits under its term, not flush with it")

        let storage = try XCTUnwrap(view.textStorage)
        let termRange = (view.markdown as NSString).range(of: "Term")
        let font = storage.attribute(.font, at: termRange.location, effectiveRange: nil) as? NSFont
        XCTAssertTrue(
            font?.fontDescriptor.symbolicTraits.contains(.bold) == true,
            "the term is the heading of the pair")
    }

    func testAFootnoteReferenceKeepsAVisibleLabel() throws {
        let view = makeView("See this[^1].\n\n[^1]: The note.\n")
        let storage = try XCTUnwrap(view.textStorage)
        let source = view.markdown as NSString
        let marker = source.range(of: "[^1]")
        let label = NSRange(location: marker.location + 2, length: 1)
        let font = storage.attribute(.font, at: label.location, effectiveRange: nil) as? NSFont
        XCTAssertNotEqual(
            font?.pointSize, EditorTheme.hiddenMarkerFontSize,
            "the label is the superscript; hiding it leaves a hole")
        XCTAssertNotNil(
            storage.attribute(.baselineOffset, at: label.location, effectiveRange: nil),
            "a footnote reference is drawn as a superscript")
        XCTAssertNotNil(
            storage.attribute(.link, at: label.location, effectiveRange: nil),
            "clicking the mark jumps to the definition")
    }

    func testHighlightAndTagArePillsNotLineSlabs() throws {
        let view = MarkdownTextView.make()
        view.dialectPolicy = .obsidianVault
        view.setMarkdown("A ==hot== word and a #tag here\n")
        let storage = try XCTUnwrap(view.textStorage)
        let text = view.markdown as NSString
        let hot = text.range(of: "hot")
        let tag = text.range(of: "#tag")
        XCTAssertNil(
            storage.attribute(.backgroundColor, at: hot.location, effectiveRange: nil),
            "highlight must not fill the line the way .backgroundColor does")
        XCTAssertNotNil(storage.attribute(.highlightRun, at: hot.location, effectiveRange: nil))
        XCTAssertNotNil(storage.attribute(.tagRun, at: tag.location, effectiveRange: nil))

        let painted = fragments(view)
        XCTAssertTrue(
            painted.contains { !$0.highlightRects.isEmpty },
            "the fragment draws a highlight pill")
        XCTAssertTrue(
            painted.contains { !$0.tagRects.isEmpty },
            "the fragment draws a tag pill")
    }

    func testIndentedCodeHidesTheLeadingFenceIndent() throws {
        let view = makeView("    let x = 1\n")
        let storage = try XCTUnwrap(view.textStorage)
        let font = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(
            font?.pointSize, EditorTheme.hiddenMarkerFontSize,
            "the four-space indent is syntax, same as a fence line")
    }

    func testATightListDoesNotSpaceEveryItemWhenALinkDefinitionForcesAResort() throws {
        // Control: items are not top-level, so they do not carry paragraph
        // spacing of their own.
        let plain = makeView("- one\n- two\n")
        XCTAssertEqual(
            try XCTUnwrap(lineStyle(plain, containing: "one")).paragraphSpacing, 0)

        let withDef = makeView("- one\n- two\n\n[foo]: https://example.test/foo\n")
        XCTAssertTrue(withDef.parsed.blocks.contains { $0.kind == .linkReferenceDefinition })
        let kinds = withDef.parsed.blocks.map(\.kind)
        let list = try XCTUnwrap(kinds.firstIndex(of: .list))
        let item = try XCTUnwrap(kinds.firstIndex(of: .listItem))
        XCTAssertLessThan(
            list, item,
            "parent List must precede ListItem after the link-def resort")
        XCTAssertEqual(
            try XCTUnwrap(lineStyle(withDef, containing: "one")).paragraphSpacing, 0,
            "scrambling open order makes every item look top-level and spaces the list")
    }

    func testADefinitionListKeepsParentBeforeChildrenWhenALinkDefinitionIsPresent() throws {
        let view = makeView("Term\n: Definition\n\n[foo]: https://example.test/foo\n")
        let kinds = view.parsed.blocks.map(\.kind)
        let list = try XCTUnwrap(kinds.firstIndex(of: .definitionList))
        let title = try XCTUnwrap(kinds.firstIndex(of: .definitionListTitle))
        XCTAssertLessThan(
            list, title,
            "parent DefinitionList must precede its title after the link-def resort")
    }

    func testALinkReferenceDefinitionCollapses() throws {
        let view = makeView("[see][foo]\n\n[foo]: https://example.test/foo\n")
        XCTAssertTrue(
            view.parsed.blocks.contains { $0.kind == .linkReferenceDefinition },
            "the definition is a construct, not leftover source")
        let storage = try XCTUnwrap(view.textStorage)
        let def = (view.markdown as NSString).range(of: "[foo]:")
        let font = storage.attribute(.font, at: def.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(
            font?.pointSize, EditorTheme.hiddenMarkerFontSize,
            "live preview hides the definition; the resolved link is what remains")
    }

    func testARevealedItemDrawsNoBulletBesideItsOwnMarker() throws {
        let source = "- first\n- second\n"
        let view = makeView(source, mode: .livePreview)
        view.setSelectedRange((source as NSString).range(of: "first"))

        let drawn = fragments(view).compactMap(\.listMarker)
        XCTAssertEqual(
            drawn, ["•"],
            "the item under the caret shows its own `- `; a bullet too would be it twice")
    }

    func testATaskItemDrawsItsCheckboxAndNoBullet() throws {
        let view = makeView("- [x] done\n")
        let fragment = try XCTUnwrap(fragments(view).first { $0.decoration.taskChecked != nil })
        XCTAssertNil(fragment.listMarker, "the checkbox is the stand-in for a task's marker")
    }

    func testAMarkerIsDrawnInsideTheSurfaceTheFragmentClaims() throws {
        // The bullet is drawn in the gutter *left* of the text, so a fragment
        // that draws one has to claim that space — otherwise it is clipped at
        // the fragment's leading edge, which is what happened to the checkbox.
        let view = makeView("- item\n")
        let fragment = try XCTUnwrap(fragments(view).first { $0.listMarker != nil })
        let leading = MarkdownLayoutFragment.checkboxX(
            textIndent: fragment.textIndent,
            indentCarriedByFragment: fragment.indentCarriedByFragment,
            gutter: MarkdownLayoutFragment.Metrics.listMarkerGutter,
            inset: 0)
        XCTAssertLessThanOrEqual(
            fragment.renderingSurfaceBounds.minX, leading,
            "the painted surface has to reach the gutter the marker is drawn in")
    }

    func testACodeFenceIsLabelledWithItsLanguageOnlyWhileCollapsed() throws {
        let source = "```swift\nlet x = 1\n```\n"
        let collapsed = makeView(source)
        XCTAssertEqual(
            fragments(collapsed).compactMap(\.blockLabel), ["SWIFT"],
            "the label stands in for the collapsed ```` ```swift ````")

        let revealed = makeView(source, mode: .livePreview)
        revealed.setSelectedRange((source as NSString).range(of: "let x = 1"))
        XCTAssertTrue(
            fragments(revealed).compactMap(\.blockLabel).isEmpty,
            "with the fence on screen, a label beside it is the same fact twice")
    }

    func testAnAlertIsLabelledWithItsFlavour() throws {
        let view = makeView("> [!WARNING]\n> mind the gap\n")
        XCTAssertEqual(
            fragments(view).compactMap(\.blockLabel), ["\(CalloutKind.warning.symbol) WARNING"])
    }

    func testAnAlertShowsItsCustomTitleBesideTheFlavour() throws {
        let view = makeView("> [!NOTE] Custom\n> body\n")
        XCTAssertEqual(
            fragments(view).compactMap(\.blockLabel), ["\(CalloutKind.note.symbol) NOTE Custom"])
        let storage = try XCTUnwrap(view.textStorage)
        let custom = (view.markdown as NSString).range(of: "Custom")
        let font = storage.attribute(.font, at: custom.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(
            font?.pointSize ?? 0, EditorTheme.hiddenMarkerFontSize, accuracy: 0.001,
            "the authored title belongs on the strip, not as a second copy of the words")
    }

    func testAPanelPaysForAStripOnlyWhenSomethingIsDrawnInIt() throws {
        // The rule is unchanged — a block does not buy space nothing occupies —
        // but what occupies the strip is no longer only the label. A code panel
        // draws a copy chip there, so an unlabelled fence now reserves the same
        // strip a labelled one does; a quote, which draws neither, still pays
        // nothing.
        let plain = makeView("```\nx\n```\n")
        let labelled = makeView("```swift\nlet x = 1\n```\n")
        let quote = makeView("> just a quote\n")

        let plainTop = try XCTUnwrap(
            fragments(plain).first { $0.decoration.hasBackground }
        ).topMargin
        let labelledTop = try XCTUnwrap(
            fragments(labelled).first { $0.blockLabel != nil }
        ).topMargin
        let quoteTop = try XCTUnwrap(
            fragments(quote).first { $0.decoration.hasBackground }
        ).topMargin

        XCTAssertEqual(
            plainTop, labelledTop, accuracy: 0.001,
            "both fences carry a copy chip, so both reserve the strip it sits in")
        XCTAssertLessThan(quoteTop, plainTop, "a quote draws nothing above its first line")
    }

    // MARK: - Blockquote nesting

    func testNestedBlockquoteIndentsScaleByQuoteDepth() throws {
        let view = makeView("> outer\n> > inner\n> > > deepest\n")
        let outer = try XCTUnwrap(lineStyle(view, containing: "outer"))
        let inner = try XCTUnwrap(lineStyle(view, containing: "inner"))
        let deepest = try XCTUnwrap(lineStyle(view, containing: "deepest"))
        let step = MarkdownLayoutFragment.Metrics.quoteIndentStep

        XCTAssertEqual(outer.firstLineHeadIndent, step, accuracy: 0.001)
        XCTAssertEqual(outer.headIndent, step, accuracy: 0.001)
        XCTAssertEqual(inner.firstLineHeadIndent, step * 2, accuracy: 0.001)
        XCTAssertEqual(inner.headIndent, step * 2, accuracy: 0.001)
        XCTAssertEqual(deepest.firstLineHeadIndent, step * 3, accuracy: 0.001)
        XCTAssertEqual(deepest.headIndent, step * 3, accuracy: 0.001)
    }

    func testBlockquoteInsideListUsesSingleLevelQuoteIndent() throws {
        let view = makeView("- list item\n  > quoted inside list\n")
        let quoted = try XCTUnwrap(lineStyle(view, containing: "quoted inside list"))
        let step = MarkdownLayoutFragment.Metrics.quoteIndentStep

        XCTAssertEqual(quoted.firstLineHeadIndent, step, accuracy: 0.001)
        XCTAssertEqual(quoted.headIndent, step, accuracy: 0.001)
    }

    func testCalloutIndentStaysFixedAtOneLevel() throws {
        let view = makeView("> [!NOTE]\n> callout body\n")
        let body = try XCTUnwrap(lineStyle(view, containing: "callout body"))

        XCTAssertEqual(body.firstLineHeadIndent, 16, accuracy: 0.001)
        XCTAssertEqual(body.headIndent, 16, accuracy: 0.001)
    }

    func testQuoteBarRectsDrawOneBarPerLevelAndClampToFragmentWidth() {
        let wide = CGRect(x: 0, y: 0, width: 200, height: 24)
        let bars = MarkdownLayoutFragment.quoteBarRects(in: wide, depth: 3)
        let step = MarkdownLayoutFragment.Metrics.quoteIndentStep
        let barWidth = MarkdownLayoutFragment.Metrics.barWidth

        XCTAssertEqual(bars.count, 3)
        XCTAssertEqual(bars[0], CGRect(x: 0, y: 0, width: barWidth, height: 24))
        XCTAssertEqual(bars[1], CGRect(x: step, y: 0, width: barWidth, height: 24))
        XCTAssertEqual(bars[2], CGRect(x: step * 2, y: 0, width: barWidth, height: 24))

        // Narrow fragment: bars must clamp inside rect.maxX without overflowing.
        let narrow = CGRect(x: 4, y: 0, width: 18, height: 24)
        let clamped = MarkdownLayoutFragment.quoteBarRects(in: narrow, depth: 4)
        XCTAssertEqual(clamped.count, 2)
        XCTAssertEqual(clamped[0], CGRect(x: 4, y: 0, width: barWidth, height: 24))
        XCTAssertEqual(clamped[1], CGRect(x: 4 + step, y: 0, width: 2, height: 24))
        XCTAssertTrue(clamped.allSatisfy { $0.maxX <= narrow.maxX })
    }
}
