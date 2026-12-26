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

    /// What is hidden, worked out the long way: every block and span scanned,
    /// everything sorted. The shipped version does neither, so the two only
    /// agree if the shortcuts are right.
    private func hiddenByScanning(
        _ document: ParsedDocument, _ selection: NSRange, _ mode: EditorMode, isEditing: Bool,
        rendered: RenderedBlocks, text: NSString?, toggles: Set<Int>, failed: Set<Int>
    ) -> [NSRange] {
        guard mode != .source else { return [] }
        let effective: EditorMode = isEditing ? mode : .reading
        let revealed = RevealPolicy.revealedBlocks(
            in: document, selection: selection, mode: effective)
        var ranges = document.markers.filter { !revealed.contains($0.block) }.map(\.range)
        for (index, block) in document.blocks.enumerated() where !revealed.contains(index) {
            switch block.kind {
            case .tableRow, .tableHead, .frontmatter:
                ranges.append(block.range)
            case .callout:
                guard let text, let fold = block.calloutFold, fold != .fixed,
                    (fold == .collapsed) != toggles.contains(block.range.location)
                else { continue }
                let title = text.lineRange(for: NSRange(location: block.range.location, length: 0))
                let start = NSMaxRange(HiddenRanges.contentRange(of: title, in: text))
                let end = NSMaxRange(HiddenRanges.contentRange(of: block.range, in: text))
                if end > start { ranges.append(NSRange(location: start, length: end - start)) }
            default:
                continue
            }
        }
        if let text {
            for span in document.spans where span.kind == .inlineHTML && span.range.length > 0 {
                let around = document.blocks.indices.filter {
                    NSIntersectionRange(document.blocks[$0].range, span.range).length > 0
                }
                let innermost = around.min {
                    document.blocks[$0].range.length < document.blocks[$1].range.length
                }
                if let innermost, revealed.contains(innermost) { continue }
                if HTMLComment.parse(text.substring(with: span.range)) { ranges.append(span.range) }
            }
        }
        ranges += rendered.collapsedRanges(
            revealed: revealed,
            selection: RevealPolicy.revealFollowsCaret(effective) ? selection : nil,
            excludingLocations: failed)
        return merged(ranges)
    }

    private func merged(_ input: [NSRange]) -> [NSRange] {
        var result: [NSRange] = []
        for range in input.filter({ $0.length > 0 }).sorted(by: { $0.location < $1.location }) {
            if let last = result.last, range.location <= NSMaxRange(last) {
                let end = max(NSMaxRange(last), NSMaxRange(range))
                result[result.count - 1] = NSRange(
                    location: last.location, length: end - last.location)
            } else {
                result.append(range)
            }
        }
        return result
    }

    func testHiddenRangesMatchAFullScanOfRandomDocuments() {
        let pieces = [
            "# Heading *one*", "Body with **bold**, `code` and [a link](https://example.com).",
            "Said <!-- an aside --> quietly, <b>not</b> hidden.", "- [ ] task\n- [x] done\n  - nested **x**",
            "| a | b |\n|---|:-:|\n| **x** | <!-- c --> |\n| y | $z$ |",
            "> [!NOTE]- Folded\n> body **b**\n> <!-- inside -->\n> - item",
            "> [!TIP]+ Open\n> | q | r |\n> |---|---|\n> | 1 | 2 |", "> [!WARNING] Fixed\n> stays",
            "> [!NOTE]- Outer\n> > [!TIP]- Inner\n> > deep", "> plain quote", "```swift\nlet x = 1\n```",
            "$$\nx^2\n$$", "```mermaid\ngraph TD; A-->B\n```", "<!-- a whole block -->", "---",
            "[[Wiki|alias]] #tag ==mark== 日本語 **太字** 👩‍👩‍👧 *é*",
        ]
        var generator = SeededGenerator(seed: 20_261_224)
        var compared = 0
        var hiddenSomething = 0
        for round in 0..<60 {
            var parts = (0..<Int.random(in: 0...9, using: &generator)).map { _ in
                pieces.randomElement(using: &generator)!
            }
            if round % 3 == 0 { parts.insert("---\ntitle: x\n---", at: 0) }
            let source = parts.joined(separator: round % 4 == 1 ? "\r\n\r\n" : "\n\n")
            let text = source as NSString
            let document = ParsedDocument.parse(source)
            let rendered = RenderedBlocks(document: document, text: text)
            for _ in 0..<20 {
                let start = Int.random(in: 0...text.length, using: &generator)
                let length = Bool.random(using: &generator)
                    ? 0 : Int.random(in: 0...(text.length - start), using: &generator)
                let selection = NSRange(location: start, length: length)
                let toggles = Set(document.blocks.filter { $0.kind == .callout }
                    .map(\.range.location).filter { _ in Bool.random(using: &generator) })
                let failed = Set(rendered.entries.map(\.range.location)
                    .filter { _ in Bool.random(using: &generator) })
                for mode in EditorMode.allCases {
                    for isEditing in [true, false] {
                        for given in [text, nil] as [NSString?] {
                            let hidden = HiddenRanges(
                                document: document, selection: selection, mode: mode,
                                isEditing: isEditing, rendered: rendered, text: given,
                                calloutToggles: toggles, failedBlockToggles: failed)
                            let expected = hiddenByScanning(
                                document, selection, mode, isEditing: isEditing,
                                rendered: rendered, text: given, toggles: toggles, failed: failed)
                            compared += 1
                            if !expected.isEmpty { hiddenSomething += 1 }
                            guard hidden.ranges == expected else {
                                XCTFail("\(mode), editing \(isEditing), \(selection) in \(source.debugDescription)")
                                return
                            }
                            // The offset arithmetic is built in the same pass.
                            XCTAssertEqual(
                                hidden.totalHiddenLength, expected.reduce(0) { $0 + $1.length })
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(hiddenSomething, compared / 3, "harness: most cases hid nothing")
    }

    func testMergingAcceptsRangesInAnyOrder() {
        var generator = SeededGenerator(seed: 7)
        for _ in 0..<2_000 {
            let input = (0..<Int.random(in: 0...12, using: &generator)).map { _ in
                NSRange(
                    location: Int.random(in: 0...40, using: &generator),
                    length: Int.random(in: 0...6, using: &generator))
            }
            let hidden = HiddenRanges(merging: input)
            let expected = merged(input)
            XCTAssertEqual(hidden.ranges, expected, "\(input)")
            for offset in 0...48 {
                let gone = expected.reduce(0) { sum, range in
                    sum + min(max(offset - range.location, 0), range.length)
                }
                XCTAssertEqual(hidden.visibleOffset(forSource: offset), offset - gone, "\(input) at \(offset)")
            }
        }
    }

    /// A document built by hand need not list its markers in order.
    func testMarkersOutOfOrderAreStillMerged() {
        let block = BlockDescriptor(
            range: NSRange(location: 0, length: 20), kind: .paragraph, depth: 0, data: 0, info: nil)
        let document = ParsedDocument(
            spans: [],
            markers: [(12, 2), (0, 2), (2, 1), (6, 0)].map {
                SyntaxMarker(range: NSRange(location: $0.0, length: $0.1), block: 0)
            },
            blocks: [block])
        XCTAssertEqual(
            HiddenRanges(document: document, selection: NSRange(), mode: .reading).ranges,
            [NSRange(location: 0, length: 3), NSRange(location: 12, length: 2)])
    }

    func testEmptyDocumentIsHandled() {
        let hidden = HiddenRanges(
            document: .empty, selection: NSRange(location: 0, length: 0))
        XCTAssertTrue(hidden.ranges.isEmpty)
    }
}
