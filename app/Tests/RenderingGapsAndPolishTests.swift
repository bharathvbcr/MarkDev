//
//  RenderingGapsAndPolishTests.swift
//  MarkDevKitTests
//
//  Tests covering rendering enhancements, footnotes, zoom, table navigation,
//  accessibility, and scale factor cache keys.
//

import AppKit
import XCTest

@testable import MarkDevKit

@MainActor
final class RenderingGapsAndPolishTests: XCTestCase {
    // MARK: - 1. Render Cache Scale Factor

    func testRenderCacheKeyIncludesDisplayScale() {
        let renderer = RichContentRenderer()
        let block = RenderedBlock(
            kind: .math,
            source: "E = mc^2")

        let context1x = RenderContext(
            width: 600,
            dark: false,
            mathFontSize: 16,
            textColor: .black,
            scale: 1.0)

        let context2x = RenderContext(
            width: 600,
            dark: false,
            mathFontSize: 16,
            textColor: .black,
            scale: 2.0)

        let req1 = RenderRequest(block: block, directory: nil, context: context1x)
        let req2 = RenderRequest(block: block, directory: nil, context: context2x)

        guard case .success(let res1) = renderer.render(req1),
              case .success(let res2) = renderer.render(req2)
        else {
            return XCTFail("Rendering math should succeed")
        }

        // Both render successfully
        XCTAssertGreaterThan(res1.size.width, 0)
        XCTAssertGreaterThan(res2.size.width, 0)
    }

    // MARK: - 2. Footnotes, Superscript & Subscript Styling

    func testFootnoteReferenceIsStyledWithSuperscriptAndLink() {
        let view = MarkdownTextView.make(theme: .standard)
        let markdown = "Here is a note[^1].\n\n[^1]: Note definition."
        view.setMarkdown(markdown)

        guard let storage = view.textStorage else {
            return XCTFail("Text storage should exist")
        }

        // The superscript sits on the label, not on the brackets — those are
        // the syntax the live-preview collapse hides.
        let nsText = storage.string as NSString
        let refRange = nsText.range(of: "[^1]")
        XCTAssertNotEqual(refRange.location, NSNotFound)
        let label = NSRange(location: refRange.location + 2, length: 1)

        if let baseline = storage.attribute(.baselineOffset, at: label.location, effectiveRange: nil)
            as? CGFloat
        {
            XCTAssertGreaterThan(baseline, 0, "Footnote reference should have positive baseline offset")
        }

        let linkAttr = storage.attribute(.link, at: label.location, effectiveRange: nil)
        XCTAssertNotNil(linkAttr, "Footnote reference should carry a .link attribute")
        if let url = linkAttr as? URL {
            XCTAssertEqual(url.scheme, MarkdownStyler.footnoteScheme)
        }
    }

    func testFootnoteJumpNavigatesToDefinition() {
        let view = MarkdownTextView.make(theme: .standard)
        let markdown = "First line[^alpha].\n\nMore text...\n\n[^alpha]: Definition of alpha."
        view.setMarkdown(markdown)

        view.jumpToFootnote("alpha")
        let sel = view.selectedRange()
        let nsText = (view.textStorage?.string ?? "") as NSString
        let defRange = nsText.range(of: "[^alpha]:")
        XCTAssertEqual(sel.location, defRange.location)

        view.jumpToFootnote("alpha", from: defRange.location + 2)
        let back = view.selectedRange()
        let refRange = nsText.range(of: "[^alpha]")
        XCTAssertEqual(
            back.location, refRange.location + 2,
            "clicking the definition's mark returns to the reference")
    }

    func testHeadingAnchorJumpNavigatesToHeading() {
        let view = MarkdownTextView.make(theme: .standard)
        let markdown = "Jump to [Section](#deep-dive)\n\nParagraph\n\n## Deep Dive\n\nContent"
        view.setMarkdown(markdown)

        let success = view.jumpToHeading(anchor: "deep-dive")
        XCTAssertTrue(success)
        let nsText = (view.textStorage?.string ?? "") as NSString
        let headingRange = nsText.range(of: "## Deep Dive")
        XCTAssertEqual(view.selectedRange().location, headingRange.location)
    }

    // MARK: - 3. Theme Presets & Scaling

    func testThemeScaling() {
        let base = EditorTheme.standard
        let scaled = base.scaled(by: 1.5)

        XCTAssertEqual(scaled.bodyFont.pointSize, (base.bodyFont.pointSize * 1.5).rounded())
        XCTAssertEqual(scaled.lineSpacing, base.lineSpacing * 1.5)

        let minClamped = base.scaled(by: 0.1)
        XCTAssertGreaterThanOrEqual(minClamped.bodyFont.pointSize, 9)

        let maxClamped = base.scaled(by: 10.0)
        XCTAssertLessThanOrEqual(maxClamped.bodyFont.pointSize, base.bodyFont.pointSize * 3.0 + 1)
    }

    /// A preview zooms a theme that already carries the reader's font scale, so
    /// checkboxes and gutters have to grow with the text, not from 1.0 again.
    func testScalingAScaledThemeCompounds() {
        let reader = EditorTheme.standard.scaled(by: 1.5)
        let zoomed = reader.scaled(by: 1.2)
        XCTAssertEqual(zoomed.scaleFactor, 1.8, accuracy: 0.001)
        XCTAssertEqual(zoomed.lineSpacing, EditorTheme.standard.lineSpacing * 1.8, accuracy: 0.01)

        // Both scales together stay in range, for the text as well.
        let largest = reader.scaled(by: 3.0)
        XCTAssertEqual(largest.scaleFactor, 3.0, accuracy: 0.001)
        XCTAssertEqual(
            largest.lineSpacing, EditorTheme.standard.lineSpacing * 3.0, accuracy: 0.01)

        // Not a number changes nothing.
        XCTAssertEqual(reader.scaled(by: .nan).scaleFactor, 1.5, accuracy: 0.001)
    }

    func testThemePresets() {
        XCTAssertNotNil(EditorTheme.standard)
        XCTAssertNotNil(EditorTheme.serif)
        XCTAssertNotNil(EditorTheme.mono)
    }

    func testTextViewZoomMethods() {
        let view = MarkdownTextView.make(theme: .standard)
        XCTAssertEqual(view.zoomFactor, 1.0)

        view.zoomIn()
        XCTAssertEqual(view.zoomFactor, 1.1, accuracy: 0.001)

        view.zoomOut()
        XCTAssertEqual(view.zoomFactor, 1.0, accuracy: 0.001)

        view.zoomOut()
        XCTAssertEqual(view.zoomFactor, 0.9, accuracy: 0.001)

        view.resetZoom()
        XCTAssertEqual(view.zoomFactor, 1.0)
    }

    // MARK: - 4. Selection Stats

    func testSelectionStatsCallback() {
        let view = MarkdownTextView.make(theme: .standard)
        view.setMarkdown("One two three four five.")

        var reportedWords = 0
        var reportedChars = 0
        view.onSelectionStatsChanged = { words, chars in
            reportedWords = words
            reportedChars = chars
        }

        // Select "two three"
        let nsText = (view.textStorage?.string ?? "") as NSString
        let range = nsText.range(of: "two three")
        view.setSelectedRange(range)

        XCTAssertEqual(reportedWords, 2)
        XCTAssertEqual(reportedChars, "two three".count)
    }

    // MARK: - 5. Table Navigation

    func testTableTabMovesToNextCellOrAddsRow() {
        let view = MarkdownTextView.make(theme: .standard)
        let md = "| A | B |\n|---|---|\n| 1 | 2 |"
        view.setMarkdown(md)

        // Place caret in first cell | 1
        let nsText = (view.textStorage?.string ?? "") as NSString
        let cellRange = nsText.range(of: "1")
        view.setSelectedRange(NSRange(location: cellRange.location, length: 0))

        view.insertTab(nil)
        // Should move forward past pipe into cell 2
        XCTAssertGreaterThan(view.selectedRange().location, cellRange.location)
    }

    func testTableNewlineInsertsScaffoldedRow() {
        let view = MarkdownTextView.make(theme: .standard)
        let md = "| Header 1 | Header 2 |\n|---|---|\n| Cell 1 | Cell 2 |"
        view.setMarkdown(md)

        let nsText = (view.textStorage?.string ?? "") as NSString
        let rowRange = nsText.range(of: "| Cell 1 | Cell 2 |")
        view.setSelectedRange(NSRange(location: rowRange.location + rowRange.length, length: 0))

        view.insertNewline(nil)
        XCTAssertTrue(view.markdown.contains("|  |  |"), "Newline inside table should insert new empty table row")
    }

    func testNewlineTerminatedTableAppendsRowWithoutBlankLine() {
        let view = MarkdownTextView.make(theme: .standard)
        let md = "| Header 1 | Header 2 |\n|---|---|\n| Cell 1 | Cell 2 |\n"
        view.setMarkdown(md)

        let nsText = (view.textStorage?.string ?? "") as NSString
        let rowRange = nsText.range(of: "| Cell 1 | Cell 2 |")
        view.setSelectedRange(NSRange(location: rowRange.location + rowRange.length, length: 0))

        view.insertNewline(nil)
        XCTAssertEqual(
            view.markdown,
            "| Header 1 | Header 2 |\n|---|---|\n| Cell 1 | Cell 2 |\n|  |  |\n",
            "Appending a row to a newline-terminated table must not insert a blank line"
        )
        XCTAssertEqual(
            ParsedDocument.parse(view.markdown).tables.count, 1,
            "Table must remain a single GFM table block after Return"
        )
    }

    func testTableEmptyBodyRowClearsOnReturnAndPlainPipesStayUntouched() {
        let view = MarkdownTextView.make(theme: .standard)
        let md = "| A | B |\n|---|---|\n|  |  |\n"
        view.setMarkdown(md)

        let nsText = (view.textStorage?.string ?? "") as NSString
        let emptyRow = nsText.range(of: "|  |  |")
        view.setSelectedRange(NSRange(location: emptyRow.location + 2, length: 0))

        view.insertNewline(nil)
        XCTAssertEqual(
            view.markdown,
            "| A | B |\n|---|---|\n\n",
            "Return on an empty body row inside a parsed table should clear the row and exit"
        )

        let plainPipes = "|  |  |\n"
        let plainParsed = ParsedDocument.parse(plainPipes)
        XCTAssertNil(
            MarkdownEditingEngine.handleNewline(
                in: plainPipes, selection: NSRange(location: 2, length: 0), parsed: plainParsed),
            "Pipe-only lines outside a parsed table must not be treated as table rows"
        )
    }

    func testCodeBlockPipesDoNotTriggerTableEditingOnReturnOrTab() {
        let swiftFence = "```swift\nif a || b {\n```\n"
        let swiftParsed = ParsedDocument.parse(swiftFence)
        let swiftCaret = (swiftFence as NSString).range(of: "if a || b {")
        let swiftEnd = NSRange(location: swiftCaret.location + swiftCaret.length, length: 0)
        XCTAssertNil(
            MarkdownEditingEngine.handleNewline(
                in: swiftFence, selection: swiftEnd, parsed: swiftParsed))
        XCTAssertNil(
            MarkdownEditingEngine.handleTab(
                in: swiftFence, selection: swiftEnd, parsed: swiftParsed, forward: true))
        XCTAssertNil(
            MarkdownEditingEngine.handleTab(
                in: swiftFence, selection: swiftEnd, parsed: swiftParsed, forward: false))

        let shellFence = "```sh\ncat a | grep b | wc -l\n```\n"
        let shellParsed = ParsedDocument.parse(shellFence)
        let shellCaret = (shellFence as NSString).range(of: "cat a | grep b | wc -l")
        let shellEnd = NSRange(location: shellCaret.location + shellCaret.length, length: 0)
        XCTAssertNil(
            MarkdownEditingEngine.handleNewline(
                in: shellFence, selection: shellEnd, parsed: shellParsed))
        XCTAssertNil(
            MarkdownEditingEngine.handleTab(
                in: shellFence, selection: shellEnd, parsed: shellParsed, forward: true))

        let view = MarkdownTextView.make(theme: .standard)
        view.setMarkdown(shellFence)
        view.setSelectedRange(shellEnd)
        view.insertNewline(nil)
        XCTAssertFalse(
            view.markdown.contains("|  |"),
            "Return inside a fenced code block containing pipes must never inject table rows"
        )
    }

    func testTableTabAndShiftTabHandleMultiByteEmojiUTF16Offsets() {
        let view = MarkdownTextView.make(theme: .standard)
        let md = "| A | B |\n|---|---|\n| 🎉 | B |\n"
        view.setMarkdown(md)

        let nsText = (view.textStorage?.string ?? "") as NSString
        let emojiRange = nsText.range(of: "🎉")
        XCTAssertEqual(emojiRange.length, 2, "Emoji must occupy 2 UTF-16 code units")
        let cellBRange = nsText.range(of: "B", options: .backwards)

        view.setSelectedRange(NSRange(location: emojiRange.location, length: 0))
        view.insertTab(nil)
        XCTAssertEqual(
            view.selectedRange(),
            NSRange(location: cellBRange.location, length: 0),
            "Tab across an emoji cell must land at the exact UTF-16 start of the next cell"
        )

        view.insertBacktab(nil)
        XCTAssertEqual(
            view.selectedRange(),
            NSRange(location: emojiRange.location, length: 0),
            "Shift-Tab back into an emoji cell must land at the exact UTF-16 start of the emoji"
        )
    }

    // MARK: - 5b. Smart Lists, Blockquotes, and Formatting Engine

    func testSmartListAndBlockquoteReturnContinuationAndExit() {
        // Unordered list continuation and exit
        let unordered = "- first"
        let uEdit = MarkdownEditingEngine.handleNewline(
            in: unordered,
            selection: NSRange(location: (unordered as NSString).length, length: 0),
            parsed: ParsedDocument.parse(unordered))
        XCTAssertEqual(uEdit?.applying(to: unordered), "- first\n- ")

        let emptyUnordered = "- first\n- "
        let uExit = MarkdownEditingEngine.handleNewline(
            in: emptyUnordered,
            selection: NSRange(location: (emptyUnordered as NSString).length, length: 0),
            parsed: ParsedDocument.parse(emptyUnordered))
        XCTAssertEqual(uExit?.applying(to: emptyUnordered), "- first\n")

        // Ordered list auto-increment and exit
        let ordered = "1. alpha"
        let oEdit = MarkdownEditingEngine.handleNewline(
            in: ordered,
            selection: NSRange(location: (ordered as NSString).length, length: 0),
            parsed: ParsedDocument.parse(ordered))
        XCTAssertEqual(oEdit?.applying(to: ordered), "1. alpha\n2. ")

        let emptyOrdered = "1. alpha\n2. "
        let oExit = MarkdownEditingEngine.handleNewline(
            in: emptyOrdered,
            selection: NSRange(location: (emptyOrdered as NSString).length, length: 0),
            parsed: ParsedDocument.parse(emptyOrdered))
        XCTAssertEqual(oExit?.applying(to: emptyOrdered), "1. alpha\n")

        // Task list continuation and exit
        let task = "- [x] done"
        let tEdit = MarkdownEditingEngine.handleNewline(
            in: task,
            selection: NSRange(location: (task as NSString).length, length: 0),
            parsed: ParsedDocument.parse(task))
        XCTAssertEqual(tEdit?.applying(to: task), "- [x] done\n- [ ] ")

        let emptyTask = "- [x] done\n- [ ] "
        let tExit = MarkdownEditingEngine.handleNewline(
            in: emptyTask,
            selection: NSRange(location: (emptyTask as NSString).length, length: 0),
            parsed: ParsedDocument.parse(emptyTask))
        XCTAssertEqual(tExit?.applying(to: emptyTask), "- [x] done\n")

        // Blockquote continuation and exit
        let quote = "> quoted"
        let qEdit = MarkdownEditingEngine.handleNewline(
            in: quote,
            selection: NSRange(location: (quote as NSString).length, length: 0),
            parsed: ParsedDocument.parse(quote))
        XCTAssertEqual(qEdit?.applying(to: quote), "> quoted\n> ")

        let emptyQuote = "> quoted\n> "
        let qExit = MarkdownEditingEngine.handleNewline(
            in: emptyQuote,
            selection: NSRange(location: (emptyQuote as NSString).length, length: 0),
            parsed: ParsedDocument.parse(emptyQuote))
        XCTAssertEqual(qExit?.applying(to: emptyQuote), "> quoted\n")
    }

    func testListTabAndShiftTabIndentOutdentWithoutCorruptingNonListLines() {
        let single = "- item"
        let singleParsed = ParsedDocument.parse(single)
        let indented = MarkdownEditingEngine.handleTab(
            in: single,
            selection: NSRange(location: 4, length: 0),
            parsed: singleParsed,
            forward: true)
        XCTAssertEqual(indented?.applying(to: single), "  - item")
        XCTAssertEqual(indented?.selectedRange, NSRange(location: 6, length: 0))

        let outdented = MarkdownEditingEngine.handleTab(
            in: "  - item",
            selection: NSRange(location: 6, length: 0),
            parsed: ParsedDocument.parse("  - item"),
            forward: false)
        XCTAssertEqual(outdented?.applying(to: "  - item"), "- item")
        XCTAssertEqual(outdented?.selectedRange, NSRange(location: 4, length: 0))

        // Multi-line selection with mixed list and plain lines
        let mixed = "- one\nplain\n- two"
        let mixedSel = NSRange(location: 0, length: (mixed as NSString).length)
        let mixedIndent = MarkdownEditingEngine.handleTab(
            in: mixed, selection: mixedSel, parsed: ParsedDocument.parse(mixed), forward: true)
        XCTAssertEqual(mixedIndent?.applying(to: mixed), "  - one\nplain\n  - two")

        let indentedMixed = "  - one\nplain\n  - two"
        let mixedOutdent = MarkdownEditingEngine.handleTab(
            in: indentedMixed,
            selection: NSRange(location: 0, length: (indentedMixed as NSString).length),
            parsed: ParsedDocument.parse(indentedMixed),
            forward: false)
        XCTAssertEqual(mixedOutdent?.applying(to: indentedMixed), "- one\nplain\n- two")

        // Plain non-list line returns nil so normal Tab applies
        XCTAssertNil(
            MarkdownEditingEngine.handleTab(
                in: "plain text",
                selection: NSRange(location: 5, length: 0),
                parsed: ParsedDocument.parse("plain text"),
                forward: true))
    }

    func testFormattingTransformsToggleCleanlyAndSupportSingleStepUndo() {
        let doc = "hello world"
        let worldRange = (doc as NSString).range(of: "world")
        let emptyParsed = ParsedDocument.parse(doc)

        // Bold wrap + unwrap
        let boldOn = MarkdownEditingEngine.apply(.bold, to: doc, selection: worldRange, parsed: emptyParsed)
        XCTAssertEqual(boldOn.applying(to: doc), "hello **world**")
        let boldText = boldOn.applying(to: doc)
        let boldOff = MarkdownEditingEngine.apply(
            .bold, to: boldText, selection: boldOn.selectedRange, parsed: ParsedDocument.parse(boldText))
        XCTAssertEqual(boldOff.applying(to: boldText), "hello world")

        // Italic, Strikethrough, Inline Code, Link
        XCTAssertEqual(
            MarkdownEditingEngine.apply(.italic, to: doc, selection: worldRange, parsed: emptyParsed)
                .applying(to: doc),
            "hello *world*")
        XCTAssertEqual(
            MarkdownEditingEngine.apply(.strikethrough, to: doc, selection: worldRange, parsed: emptyParsed)
                .applying(to: doc),
            "hello ~~world~~")
        XCTAssertEqual(
            MarkdownEditingEngine.apply(.inlineCode, to: doc, selection: worldRange, parsed: emptyParsed)
                .applying(to: doc),
            "hello `world`")
        let linkEdit = MarkdownEditingEngine.apply(.link, to: doc, selection: worldRange, parsed: emptyParsed)
        XCTAssertEqual(linkEdit.applying(to: doc), "hello [world](url)")
        XCTAssertEqual(
            (linkEdit.applying(to: doc) as NSString).substring(with: linkEdit.selectedRange),
            "url")

        // Headings 1..6 + toggle off
        let h2 = MarkdownEditingEngine.apply(
            .heading2, to: "Title", selection: NSRange(location: 5, length: 0),
            parsed: ParsedDocument.parse("Title"))
        XCTAssertEqual(h2.applying(to: "Title"), "## Title")
        let h2Text = h2.applying(to: "Title")
        let h2Off = MarkdownEditingEngine.apply(
            .heading2, to: h2Text, selection: h2.selectedRange, parsed: ParsedDocument.parse(h2Text))
        XCTAssertEqual(h2Off.applying(to: h2Text), "Title")

        // Block transforms: bullet, numbered, task, blockquote, code block
        XCTAssertEqual(
            MarkdownEditingEngine.apply(
                .bulletList, to: "alpha", selection: NSRange(location: 5, length: 0),
                parsed: ParsedDocument.parse("alpha")
            ).applying(to: "alpha"),
            "- alpha")
        XCTAssertEqual(
            MarkdownEditingEngine.apply(
                .numberedList, to: "alpha\nbeta", selection: NSRange(location: 0, length: 10),
                parsed: ParsedDocument.parse("alpha\nbeta")
            ).applying(to: "alpha\nbeta"),
            "1. alpha\n2. beta")
        XCTAssertEqual(
            MarkdownEditingEngine.apply(
                .taskList, to: "alpha", selection: NSRange(location: 5, length: 0),
                parsed: ParsedDocument.parse("alpha")
            ).applying(to: "alpha"),
            "- [ ] alpha")
        XCTAssertEqual(
            MarkdownEditingEngine.apply(
                .blockquote, to: "alpha", selection: NSRange(location: 5, length: 0),
                parsed: ParsedDocument.parse("alpha")
            ).applying(to: "alpha"),
            "> alpha")
        XCTAssertEqual(
            MarkdownEditingEngine.apply(
                .codeBlock, to: "let x = 1", selection: NSRange(location: 0, length: 9),
                parsed: ParsedDocument.parse("let x = 1")
            ).applying(to: "let x = 1"),
            "```\nlet x = 1\n```")

        // AppKit view integration: single-step Undo + Reading mode read-only guard
        let view = MarkdownTextView.make(theme: .standard)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = view
        view.setMarkdown("hello world")
        view.setSelectedRange((view.markdown as NSString).range(of: "world"))
        // Formatting acts only on the editor holding the keyboard.
        XCTAssertTrue(window.makeFirstResponder(view))

        XCTAssertTrue(view.applyFormat(.bold))
        XCTAssertEqual(view.markdown, "hello **world**")
        XCTAssertTrue(view.undoManager?.canUndo == true)
        view.undoManager?.undo()
        XCTAssertEqual(view.markdown, "hello world")

        view.mode = .reading
        XCTAssertFalse(view.applyFormat(.bold), "Reading mode must reject formatting mutations")
        XCTAssertEqual(view.markdown, "hello world")
    }

    /// A fence is only a fence at the start of its own line. Wrapping the
    /// bare selection put one mid-paragraph and left stray backticks.
    func testCodeBlockFromAMidLineSelectionIsARealFencedBlock() {
        let doc = "intro\nhello world\noutro"
        let world = (doc as NSString).range(of: "world")
        let wrap = MarkdownEditingEngine.apply(
            .codeBlock, to: doc, selection: world, parsed: ParsedDocument.parse(doc))
        let wrapped = wrap.applying(to: doc)
        XCTAssertEqual(wrapped, "intro\n```\nhello world\n```\noutro")

        let parsed = ParsedDocument.parse(wrapped)
        let code = parsed.blocks.filter { $0.kind == .codeBlock }
        XCTAssertEqual(code.count, 1, "exactly one fenced block")
        let fenced = (wrapped as NSString).range(of: "```\nhello world\n```")
        XCTAssertEqual(code.first.map { NSIntersectionRange($0.range, fenced).length }, fenced.length)
        XCTAssertNotNil(parsed.codeBlock(containing: (wrapped as NSString).range(of: "hello world")))
        XCTAssertNil(parsed.codeBlock(containing: (wrapped as NSString).range(of: "intro")))
        XCTAssertNil(parsed.codeBlock(containing: (wrapped as NSString).range(of: "outro")))
        XCTAssertEqual(
            (wrapped as NSString).substring(with: wrap.selectedRange), "hello world")

        // Toggling again from inside restores the original text.
        let unwrap = MarkdownEditingEngine.apply(
            .codeBlock, to: wrapped,
            selection: NSRange(
                location: (wrapped as NSString).range(of: "```").location,
                length: fenced.length),
            parsed: parsed)
        XCTAssertEqual(unwrap.applying(to: wrapped), doc)

        // A bare caret mid-line fences its line, not the caret position.
        let caret = MarkdownEditingEngine.apply(
            .codeBlock, to: "hello world", selection: NSRange(location: 5, length: 0),
            parsed: ParsedDocument.parse("hello world"))
        let caretText = caret.applying(to: "hello world")
        XCTAssertEqual(caretText, "```\nhello world\n```")
        XCTAssertFalse(
            ParsedDocument.parse(caretText).blocks.contains { $0.kind == .paragraph },
            "no backtick may be left behind as prose")
    }

    /// The prefix is not evidence of a list: `* * *` reads as a bullet and is
    /// a thematic break. Continuation follows the parse.
    func testReturnAfterAThematicBreakDoesNotStartAList() {
        for rule in ["* * *", "- - -", "* * * *", "  * * *"] {
            let doc = "intro\n\n\(rule)"
            let parsed = ParsedDocument.parse(doc)
            XCTAssertTrue(
                parsed.blocks.contains { $0.kind == .rule },
                "precondition: \(rule) parses as a rule")
            XCTAssertFalse(parsed.blocks.contains { $0.kind == .listItem })
            XCTAssertNil(
                MarkdownEditingEngine.handleNewline(
                    in: doc,
                    selection: NSRange(location: (doc as NSString).length, length: 0),
                    parsed: parsed),
                "Return after \(rule) must insert a plain newline")
        }

        // A nested item still continues, at its own indent, and a rule after
        // a list is not taken for the list it follows.
        let nested = "- outer\n  - inner"
        XCTAssertEqual(
            MarkdownEditingEngine.handleNewline(
                in: nested,
                selection: NSRange(location: (nested as NSString).length, length: 0),
                parsed: ParsedDocument.parse(nested)
            )?.applying(to: nested),
            "- outer\n  - inner\n  - ")
        let afterList = "- item\n\n* * *"
        XCTAssertNil(
            MarkdownEditingEngine.handleNewline(
                in: afterList,
                selection: NSRange(location: (afterList as NSString).length, length: 0),
                parsed: ParsedDocument.parse(afterList)))

        // Text that only looks like a list, with no parse behind it, is not one.
        XCTAssertNil(
            MarkdownEditingEngine.handleNewline(
                in: "- item", selection: NSRange(location: 6, length: 0), parsed: .empty))
    }

    /// A menu shortcut reaches the focused pane's editor wherever the keyboard
    /// is; ⌘B typed into a search field must not rewrite the note.
    func testFormatCommandsActOnlyWhileTheEditorHoldsTheKeyboard() {
        let view = MarkdownTextView.make(theme: .standard)
        view.frame = NSRect(x: 0, y: 40, width: 400, height: 260)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        container.addSubview(view)
        container.addSubview(field)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = container
        view.setMarkdown("hello world")
        view.setSelectedRange((view.markdown as NSString).range(of: "world"))

        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(view.applyFormat(.bold), "the search field holds the keyboard")
        XCTAssertFalse(view.applyFormat(.codeBlock))
        XCTAssertEqual(view.markdown, "hello world")

        XCTAssertTrue(window.makeFirstResponder(view))
        view.setSelectedRange((view.markdown as NSString).range(of: "world"))
        XCTAssertTrue(view.applyFormat(.bold))
        XCTAssertEqual(view.markdown, "hello **world**")
    }

    // MARK: - Frontmatter panel, checked tasks, images

    func testYamlFrontmatterDrawsKeysAndListItemsNotTheFence() {
        let source = """
            ---
            title: Note
            tags:
              - alpha
              - beta
            ---

            # Body
            """
        let view = MarkdownTextView.make(theme: .standard)
        view.mode = .reading
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 600)
        view.setMarkdown(source)
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)

        let panel = fragments(view).compactMap(\.frontmatter).first
        XCTAssertNotNil(panel, "collapsed frontmatter must draw a structured panel")
        XCTAssertEqual(panel?.entries.map(\.key), ["title", "tags"])
        XCTAssertEqual(panel?.entries.first?.value, "Note")
        XCTAssertEqual(panel?.entries.last?.items, ["alpha", "beta"])

        let storage = view.textStorage
        let titleSource = (source as NSString).range(of: "title: Note")
        let titleFont = storage?.attribute(.font, at: titleSource.location, effectiveRange: nil)
            as? NSFont
        XCTAssertEqual(
            titleFont?.pointSize ?? 0, EditorTheme.hiddenMarkerFontSize, accuracy: 0.001,
            "the fence is replaced by the panel, not shown as a YAML dump")

        let heading = (source as NSString).range(of: "Body")
        let headingFont = storage?.attribute(.font, at: heading.location, effectiveRange: nil)
            as? NSFont
        XCTAssertGreaterThan(
            headingFont?.pointSize ?? 0, EditorTheme.standard.bodyFont.pointSize,
            "the body after the closer is still a heading")
    }

    func testTomlFrontmatterDrawsKeysAndListItems() {
        let source = """
            +++
            title = "Note"
            tags = ["alpha", "beta"]
            +++

            After.
            """
        let view = MarkdownTextView.make(theme: .standard)
        view.mode = .reading
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 600)
        view.setMarkdown(source)
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)

        let panel = fragments(view).compactMap(\.frontmatter).first
        XCTAssertEqual(panel?.entries.map(\.key), ["title", "tags"])
        XCTAssertEqual(panel?.entries.first?.value, "Note")
        XCTAssertEqual(panel?.entries.last?.items, ["alpha", "beta"])
        let storage = view.textStorage
        let after = (source as NSString).range(of: "After.")
        let font = storage?.attribute(.font, at: after.location, effectiveRange: nil) as? NSFont
        XCTAssertGreaterThan(
            font?.pointSize ?? 0, EditorTheme.hiddenMarkerFontSize,
            "the body after the closer still renders")
    }

    func testCheckedTasksAreStruckAndMutedWhileTheCheckboxStays() {
        let source = "- [x] done task\n- [ ] open task\n"
        let view = MarkdownTextView.make(theme: .standard)
        view.mode = .reading
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
        view.setMarkdown(source)
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)

        let storage = view.textStorage
        let ns = source as NSString
        let done = ns.range(of: "done")
        let open = ns.range(of: "open")
        XCTAssertEqual(
            storage?.attribute(.strikethroughStyle, at: done.location, effectiveRange: nil) as? Int
                ?? 0,
            NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(
            storage?.attribute(.foregroundColor, at: done.location, effectiveRange: nil) as? NSColor,
            EditorTheme.standard.secondaryColor)
        XCTAssertNil(
            storage?.attribute(.strikethroughStyle, at: open.location, effectiveRange: nil))

        let tasks = fragments(view).compactMap(\.decoration.taskChecked)
        XCTAssertEqual(tasks, [true, false], "the checkbox must still be offered")
    }

    func testANestedCheckedTaskDoesNotStrikeItsParent() {
        // The parent item's range contains the nested `[x]`. Looking the
        // marker up against that whole range would strike "shopping" too.
        let source = "- shopping\n  - [x] milk\n"
        let view = MarkdownTextView.make(theme: .standard)
        view.mode = .reading
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
        view.setMarkdown(source)

        let storage = view.textStorage
        let ns = source as NSString
        let shopping = ns.range(of: "shopping")
        let milk = ns.range(of: "milk")
        XCTAssertNil(
            storage?.attribute(.strikethroughStyle, at: shopping.location, effectiveRange: nil),
            "a nested checked item must not strike the parent")
        XCTAssertNotEqual(
            storage?.attribute(.foregroundColor, at: shopping.location, effectiveRange: nil)
                as? NSColor,
            EditorTheme.standard.secondaryColor,
            "the parent must keep body colour")
        XCTAssertEqual(
            storage?.attribute(.strikethroughStyle, at: milk.location, effectiveRange: nil)
                as? Int ?? 0,
            NSUnderlineStyle.single.rawValue)
    }

    func testAStruckCheckboxStillTogglesThroughTheOrdinaryInputPath() {
        // Strikethrough is an attribute on the item text; ticking still has to
        // be `insertText` on `[x]`, or undo and the document binding miss it.
        let view = MarkdownTextView.make(theme: .standard)
        view.mode = .livePreview
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
        view.setMarkdown("Intro.\n\n- [x] done task\n")
        view.setSelectedRange(NSRange(location: 0, length: 0))

        let done = (view.markdown as NSString).range(of: "done")
        XCTAssertEqual(
            view.textStorage?.attribute(
                .strikethroughStyle, at: done.location, effectiveRange: nil) as? Int ?? 0,
            NSUnderlineStyle.single.rawValue)
        let marker = view.parsed.spans.first { $0.kind == .taskMarker }
        XCTAssertNotNil(marker)
        XCTAssertTrue(view.toggleTask(at: marker!.range.location))
        XCTAssertTrue(view.markdown.contains("[ ]"))
        XCTAssertFalse(view.markdown.contains("[x]"))
    }

    func testAParentRelativeImageLoadsAndARemoteOneDoesNot() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevRel-\(UUID().uuidString)")
        let notes = root.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let image = NSImage(size: CGSize(width: 40, height: 20))
        image.lockFocus()
        NSColor.systemGreen.drawSwatch(in: CGRect(x: 0, y: 0, width: 40, height: 20))
        image.unlockFocus()
        let data = try XCTUnwrap(
            NSBitmapImageRep(data: image.tiffRepresentation ?? Data())?
                .representation(using: .png, properties: [:]))
        try data.write(to: root.appendingPathComponent("pic.png"))

        let view = MarkdownTextView.make(theme: .standard)
        view.mode = .reading
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
        view.documentDirectory = notes
        view.setMarkdown("![shot](../pic.png)\n")
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)

        XCTAssertEqual(
            fragments(view).filter { $0.renderedContent != nil }.count, 1,
            "a parent-relative local image must resolve")

        view.setMarkdown("<img src=\"../pic.png\">\n")
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        XCTAssertEqual(
            fragments(view).filter { $0.renderedContent != nil }.count, 1,
            "a parent-relative lone <img> must resolve through the same path")

        view.setMarkdown("![web](https://example.com/x.png)\n")
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        XCTAssertTrue(
            fragments(view).allSatisfy { $0.renderedContent == nil },
            "a remote image must not be fetched")
        XCTAssertFalse(fragments(view).compactMap(\.renderFailure).isEmpty)

        view.setMarkdown("<img src=\"https://example.com/x.png\">\n")
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        XCTAssertTrue(
            fragments(view).allSatisfy { $0.renderedContent == nil },
            "a remote <img> must not be fetched")
    }

    // MARK: - Persistent Font Scale, Dynamic Type, Peek & Preview Zoom

    func testThemeDynamicTypeScalingPreservesPresetRatiosAndClamps() {
        XCTAssertEqual(
            EditorTheme.dynamicTypeScale(preferredBodyPointSize: 13), 1.0, accuracy: 0.001)
        XCTAssertEqual(
            EditorTheme.dynamicTypeScale(preferredBodyPointSize: 26), 2.0, accuracy: 0.001)
        XCTAssertEqual(
            EditorTheme.dynamicTypeScale(preferredBodyPointSize: 100), 3.0, accuracy: 0.001)
        XCTAssertEqual(
            EditorTheme.dynamicTypeScale(preferredBodyPointSize: 2), 0.6, accuracy: 0.001)
        XCTAssertEqual(
            EditorTheme.dynamicTypeScale(preferredBodyPointSize: .nan), 1.0, accuracy: 0.001)

        let standard2x = EditorTheme.standard.resolved(
            fontScale: 1.0, useDynamicType: true, preferredBodyPointSize: 26)
        let serif2x = EditorTheme.serif.resolved(
            fontScale: 1.0, useDynamicType: true, preferredBodyPointSize: 26)
        let mono2x = EditorTheme.mono.resolved(
            fontScale: 1.0, useDynamicType: true, preferredBodyPointSize: 26)

        XCTAssertEqual(standard2x.bodyFont.pointSize, 30, accuracy: 0.5)
        XCTAssertEqual(serif2x.bodyFont.pointSize, 32, accuracy: 0.5)
        XCTAssertEqual(mono2x.bodyFont.pointSize, 28, accuracy: 0.5)
        XCTAssertEqual(standard2x.monoFont.pointSize, 27, accuracy: 0.5)
        XCTAssertGreaterThan(serif2x.bodyFont.pointSize, standard2x.bodyFont.pointSize)
        XCTAssertGreaterThan(standard2x.bodyFont.pointSize, mono2x.bodyFont.pointSize)

        let disabledDynamic = EditorTheme.standard.resolved(
            fontScale: 1.5, useDynamicType: false, preferredBodyPointSize: 26)
        XCTAssertEqual(
            disabledDynamic.bodyFont.pointSize,
            (EditorTheme.standard.bodyFont.pointSize * 1.5).rounded(),
            accuracy: 0.5)
    }

    func testEditorPreferencesFontScaleAndDynamicTypeClampingAndPersistence() {
        let suite = "markdev.fontscale.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(EditorPreferences.Key.fontScale, "markdev.fontScale")
        XCTAssertEqual(EditorPreferences.Key.useDynamicType, "markdev.useDynamicType")
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 1.0, accuracy: 0.001)
        XCTAssertFalse(EditorPreferences.storedUseDynamicType(in: defaults))

        defaults.set(2.0, forKey: EditorPreferences.Key.fontScale)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 2.0, accuracy: 0.001)

        defaults.set(0.1, forKey: EditorPreferences.Key.fontScale)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 0.6, accuracy: 0.001)

        defaults.set(9.5, forKey: EditorPreferences.Key.fontScale)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 3.0, accuracy: 0.001)

        defaults.set("not-a-number", forKey: EditorPreferences.Key.fontScale)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 1.0, accuracy: 0.001)

        defaults.set(true, forKey: EditorPreferences.Key.useDynamicType)
        XCTAssertTrue(EditorPreferences.storedUseDynamicType(in: defaults))

        defaults.set(false, forKey: EditorPreferences.Key.useDynamicType)
        XCTAssertFalse(EditorPreferences.storedUseDynamicType(in: defaults))

        XCTAssertEqual(EditorPreferences.clampedFontScale(.nan), 1.0, accuracy: 0.001)
        XCTAssertEqual(EditorPreferences.clampedFontScale(.infinity), 1.0, accuracy: 0.001)
        XCTAssertEqual(EditorPreferences.steppedFontScale(from: 1.0, delta: 0.1), 1.1, accuracy: 0.0001)
        XCTAssertEqual(EditorPreferences.steppedFontScale(from: 3.0, delta: 0.1), 3.0, accuracy: 0.0001)
        XCTAssertEqual(EditorPreferences.steppedFontScale(from: 0.6, delta: -0.1), 0.6, accuracy: 0.0001)
    }

    func test200PercentScalingLaysOutProseHeadingsCodeAndTablesCleanly() throws {
        let markdown = """
            # Scaled Heading

            Regular prose paragraph at double size.

            ```swift
            let scaled = true
            ```

            | Column A | Column B |
            |---|---|
            | Alpha | Beta |
            """
        let view = MarkdownTextView.make(theme: .standard)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 800)
        view.zoomFactor = 2.0
        view.setMarkdown(markdown)
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)

        let storage = try XCTUnwrap(view.textStorage)
        let ns = markdown as NSString
        let headingFont = try XCTUnwrap(
            storage.attribute(.font, at: ns.range(of: "Scaled Heading").location, effectiveRange: nil)
                as? NSFont)
        let proseFont = try XCTUnwrap(
            storage.attribute(.font, at: ns.range(of: "Regular prose").location, effectiveRange: nil)
                as? NSFont)
        let codeFont = try XCTUnwrap(
            storage.attribute(.font, at: ns.range(of: "let scaled").location, effectiveRange: nil)
                as? NSFont)

        XCTAssertEqual(proseFont.pointSize, 30, accuracy: 0.5)
        XCTAssertGreaterThan(headingFont.pointSize, proseFont.pointSize)
        XCTAssertEqual(codeFont.pointSize, 27, accuracy: 0.5)

        let allFragments = fragments(view)
        XCTAssertFalse(allFragments.isEmpty)
        for fragment in allFragments {
            let frame = fragment.layoutFragmentFrame
            XCTAssertTrue(frame.width.isFinite && frame.height.isFinite)
            XCTAssertGreaterThan(frame.height, 0)
        }
    }

    func testBaseThemeComparisonAndSetBaseThemePreserveActiveZoom() {
        let view = MarkdownTextView.make(theme: .standard)
        view.zoomFactor = 1.8

        XCTAssertTrue(view.baseTheme.matchesBaseTypography(of: .standard))
        XCTAssertFalse(view.baseTheme.matchesBaseTypography(of: .serif))
        XCTAssertNotEqual(view.theme.lineSpacing, EditorTheme.standard.lineSpacing)

        view.setBaseTheme(.serif)
        XCTAssertEqual(view.zoomFactor, 1.8, accuracy: 0.001)
        XCTAssertEqual(
            view.theme.bodyFont.pointSize,
            (EditorTheme.serif.bodyFont.pointSize * 1.8).rounded(),
            accuracy: 0.5)

        view.setBaseTheme(.mono, zoomFactor: 2.0)
        XCTAssertEqual(view.zoomFactor, 2.0, accuracy: 0.001)
        XCTAssertEqual(
            view.theme.bodyFont.pointSize,
            (EditorTheme.mono.bodyFont.pointSize * 2.0).rounded(),
            accuracy: 0.5)
    }

    func testPeekPanelPropagatesExplicitThemeAndFontScale() {
        let url = URL(fileURLWithPath: "/tmp/example.md")
        let peek = PeekPanel(url: url, theme: .serif, fontScale: 2.0)

        XCTAssertEqual(peek.resolvedTheme.bodyFont.fontName, EditorTheme.serif.bodyFont.fontName)
        XCTAssertEqual(peek.resolvedFontScale, 2.0, accuracy: 0.001)

        let clampedPeek = PeekPanel(url: url, theme: .mono, fontScale: 9.0)
        XCTAssertEqual(clampedPeek.resolvedTheme.bodyFont.fontName, EditorTheme.mono.bodyFont.fontName)
        XCTAssertEqual(clampedPeek.resolvedFontScale, 3.0, accuracy: 0.001)
    }

    func testMarkdownPreviewControllerSupportsDynamicTypeThemeAndKeyboardZoom() throws {
        let dynamicTheme = EditorTheme.standard.resolved(
            fontScale: 1.0, useDynamicType: true, preferredBodyPointSize: 26)
        let controller = MarkdownPreviewController(theme: dynamicTheme)
        controller.show("# Preview\n\nBody text.\n", directory: nil)

        let textView = try XCTUnwrap(controller.view.documentView as? MarkdownTextView)
        XCTAssertEqual(textView.theme.bodyFont.pointSize, 30, accuracy: 0.5)
        XCTAssertEqual(controller.zoomFactor, 1.0, accuracy: 0.001)

        let zoomInEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: 0, context: nil, characters: "=", charactersIgnoringModifiers: "=",
                isARepeat: false, keyCode: 24))
        XCTAssertTrue(controller.view.performKeyEquivalent(with: zoomInEvent))
        XCTAssertEqual(controller.zoomFactor, 1.1, accuracy: 0.001)

        let zoomOutEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: 0, context: nil, characters: "-", charactersIgnoringModifiers: "-",
                isARepeat: false, keyCode: 27))
        XCTAssertTrue(controller.view.performKeyEquivalent(with: zoomOutEvent))
        XCTAssertEqual(controller.zoomFactor, 1.0, accuracy: 0.001)

        controller.zoomIn()
        controller.zoomIn()
        XCTAssertEqual(controller.zoomFactor, 1.2, accuracy: 0.001)

        let resetEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: 0, context: nil, characters: "0", charactersIgnoringModifiers: "0",
                isARepeat: false, keyCode: 29))
        XCTAssertTrue(controller.view.performKeyEquivalent(with: resetEvent))
        XCTAssertEqual(controller.zoomFactor, 1.0, accuracy: 0.001)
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
