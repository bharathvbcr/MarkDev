//
//  RevealPolicyTests.swift
//  MarkDevKitTests
//

import XCTest

@testable import MarkDevKit

final class RevealPolicyTests: XCTestCase {
    /// `# Title\n\n**bold** text` — two blocks well apart.
    private let source = "# Title\n\n**bold** text"

    func testCaretInAHeadingRevealsOnlyThatBlock() {
        let doc = ParsedDocument.parse(source)
        let hidden = HiddenRanges(document: doc, selection: NSRange(location: 2, length: 0))

        // The `# ` is revealed, so it must not be collapsed.
        XCTAssertFalse(
            hidden.ranges.contains { $0.location == 0 },
            "the caret's own block should keep its syntax visible")
        // The `**` further down is in another block and stays hidden.
        XCTAssertTrue(
            hidden.ranges.contains { $0.location >= 9 },
            "other blocks stay collapsed")
    }

    func testSourceModeHidesNothing() {
        let doc = ParsedDocument.parse(source)
        let hidden = HiddenRanges(document: doc, selection: NSRange(location: 0, length: 0), mode: .source)
        XCTAssertTrue(hidden.ranges.isEmpty)
    }

    func testReadingModeHidesEverythingHideable() {
        let doc = ParsedDocument.parse(source)
        let hidden = HiddenRanges(
            document: doc, selection: NSRange(location: 2, length: 0), mode: .reading)
        XCTAssertFalse(
            hidden.ranges.isEmpty, "reading mode ignores the caret and hides syntax")
    }

    func testCaretAtBlockEndStillRevealsIt() {
        // Typing at the end of a heading must not make its `# ` vanish
        // mid-keystroke.
        let doc = ParsedDocument.parse("# Title")
        let end = ("# Title" as NSString).length
        let hidden = HiddenRanges(document: doc, selection: NSRange(location: end, length: 0))
        XCTAssertTrue(hidden.ranges.isEmpty, "caret at end of block keeps it revealed")
    }

    func testTaskMarkersHideNowThatACheckboxIsDrawn() {
        // Hiding `- [x]` is only safe because the layout fragment draws a
        // checkbox in its place — the decoration below is what earns it.
        let doc = ParsedDocument.parse("- [x] done\n- [ ] todo")
        let hidden = HiddenRanges(
            document: doc, selection: NSRange(location: 0, length: 0), mode: .reading)
        guard let task = doc.spans.first(where: { $0.kind == .taskMarker }) else {
            return XCTFail("expected a task marker span")
        }
        XCTAssertTrue(
            hidden.ranges.contains { NSIntersectionRange($0, task.range).length > 0 },
            "the `[x]` should collapse behind its drawn checkbox")

        let decoration = BlockDecoration.decoration(for: task.range, in: doc)
        XCTAssertEqual(
            decoration.taskChecked, true,
            "a checked item must resolve to a ticked checkbox, or hiding loses it")
    }

    func testAnUncheckedTaskResolvesToAnEmptyBox() {
        let doc = ParsedDocument.parse("- [ ] todo")
        guard let task = doc.spans.first(where: { $0.kind == .taskMarker }) else {
            return XCTFail("expected a task marker span")
        }
        XCTAssertEqual(BlockDecoration.decoration(for: task.range, in: doc).taskChecked, false)
    }

    func testHorizontalRulesHideBehindTheirDrawnLine() {
        let doc = ParsedDocument.parse("a\n\n---\n\nb")
        let hidden = HiddenRanges(
            document: doc, selection: NSRange(location: 0, length: 0), mode: .reading)
        guard let rule = doc.blocks.first(where: { $0.kind == .rule }) else {
            return XCTFail("expected a rule block")
        }
        XCTAssertTrue(
            hidden.ranges.contains { NSIntersectionRange($0, rule.range).length > 0 },
            "the `---` should collapse behind the line drawn for it")
        XCTAssertEqual(
            BlockDecoration.decoration(for: rule.range, in: doc), .rule,
            "and that line must actually be drawn")
    }

    func testSelectionSpanningBlocksRevealsAllOfThem() {
        let doc = ParsedDocument.parse(source)
        let all = NSRange(location: 0, length: (source as NSString).length)
        let revealed = RevealPolicy.revealedBlocks(in: doc, selection: all)
        XCTAssertEqual(revealed.count, doc.blocks.count)
    }

    func testAnUnfocusedEditorRevealsNothing() {
        // Syntax is revealed because the caret is somewhere. With no keyboard
        // focus there is no caret in play, and showing markers would make a
        // note look like raw source the instant it opens.
        let doc = ParsedDocument.parse(source)
        let hidden = HiddenRanges(
            document: doc, selection: NSRange(location: 2, length: 0), isEditing: false)
        let focused = HiddenRanges(
            document: doc, selection: NSRange(location: 2, length: 0), isEditing: true)

        XCTAssertGreaterThan(
            hidden.ranges.count, focused.ranges.count,
            "an unfocused editor should hide at least as much as a focused one")
        XCTAssertTrue(
            hidden.ranges.contains { $0.location == 0 },
            "the heading's `# ` should be collapsed when unfocused")
    }

    func testSourceModeStillShowsEverythingWhenUnfocused() {
        // Source mode is an explicit user choice and outranks focus.
        let doc = ParsedDocument.parse(source)
        let hidden = HiddenRanges(
            document: doc, selection: NSRange(location: 0, length: 0),
            mode: .source, isEditing: false)
        XCTAssertTrue(hidden.ranges.isEmpty)
    }

    /// The answer comes from a window around the selection. It has to be the one
    /// a look at every block gives, wherever the selection is.
    func testTheRevealedBlocksAreTheOnesAFullScanFinds() {
        let source = """
            # Title

            Text **bold**.
            > quote
            > - nested
            >   - deeper

            | a | b |
            |---|---|
            | | x |
            | c | d |
            - [ ] task

            ```
            code
            ```
            | e |
            |---|

            [ref]: x.md
            Last.
            """
        let document = ParsedDocument.parse(source)
        let length = (source as NSString).length
        func scan(_ selection: NSRange) -> Set<Int> {
            func touches(_ block: NSRange) -> Bool {
                selection.length == 0
                    ? selection.location >= block.location
                        && selection.location <= NSMaxRange(block)
                    : selection.location < NSMaxRange(block)
                        && NSMaxRange(selection) > block.location
            }
            var found = Set(
                document.blocks.indices.filter { touches(document.blocks[$0].range) })
            let tables = found.filter { document.blocks[$0].kind == .table }
            for index in document.blocks.indices
            where tables.contains(where: {
                NSIntersectionRange(document.blocks[$0].range, document.blocks[index].range)
                    .length > 0
            }) { found.insert(index) }
            return found
        }
        XCTAssertGreaterThan(document.tables.count, 1)
        for start in 0...length + 2 {
            for size in [0, 1, 2, 7, 40, length] {
                let selection = NSRange(location: start, length: size)
                XCTAssertEqual(
                    RevealPolicy.revealedBlocks(in: document, selection: selection),
                    scan(selection), "\(selection)")
            }
        }
        XCTAssertEqual(
            RevealPolicy.revealedBlocks(
                in: document, selection: NSRange(location: NSNotFound, length: 0)), [])
    }

    func testEmptyDocumentIsHandled() {
        let hidden = HiddenRanges(
            document: .empty, selection: NSRange(location: 0, length: 0))
        XCTAssertTrue(hidden.ranges.isEmpty)
    }
}
