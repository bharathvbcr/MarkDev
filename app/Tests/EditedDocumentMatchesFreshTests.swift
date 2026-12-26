//
//  EditedDocumentMatchesFreshTests.swift
//  MarkDevKitTests
//
//  An edit restyles part of the document. Whatever part that is, the result has
//  to be the document a reader would get by closing the note and opening it
//  again.
//

import AppKit
import XCTest

@testable import MarkDevKit

/// Compares an edited view with one that has just opened the same text.
///
/// The comparison covers the whole storage, every layout fragment and the
/// pixels, because an edit whose scope is too small leaves its damage *outside*
/// the scope, where nothing that looks at the edited block would see it. The
/// edited view is laid out before each edit and never invalidated by hand:
/// `invalidateLayout(for: documentRange)` would throw away the stale fragments
/// these tests are looking for.
@MainActor
final class EditedDocumentMatchesFreshTests: XCTestCase {

    // MARK: - Harness

    private func open(
        _ markdown: String, width: CGFloat = 620, caret: Int = 0,
        theme: EditorTheme = .standard, directory: URL? = nil,
        appearance: NSAppearance.Name = .aqua
    ) -> MarkdownTextView {
        let view = makeView(theme: theme)
        view.appearance = NSAppearance(named: appearance)
        view.documentDirectory = directory
        view.frame = NSRect(x: 0, y: 0, width: width, height: 900)
        XCTAssertTrue(view.setMarkdown(markdown))
        view.flushPendingParse()
        place(caret, in: view)
        settle(view)
        return view
    }

    /// Fixed, so that two views made a moment apart are drawn alike whichever
    /// display is active at the time.
    private static let scale: CGFloat = 2

    private func makeView(theme: EditorTheme = .standard) -> MarkdownTextView {
        let view = MarkdownTextView.make(theme: theme)
        view.windowlessScale = Self.scale
        // The system's checker marks words in its own time, in one view and not
        // yet in the other. Its marks are AppKit's, not what is compared here.
        view.isContinuousSpellCheckingEnabled = false
        return view
    }

    /// Twice: a caret aimed into collapsed source lands on its edge, which
    /// reveals it, and then lands where it was aimed.
    private func place(_ caret: Int, in view: MarkdownTextView) {
        for _ in 0..<2 { view.setSelectedRange(NSRange(location: caret, length: 0)) }
    }

    /// The layout and display a window would give the view, and no more.
    ///
    /// Repeated until the view stops growing: laying the text out is what sets
    /// its height, and the part below the old height is only drawn after that.
    private func settle(_ view: MarkdownTextView) {
        for _ in 0..<4 {
            let height = view.frame.height
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            if let manager = view.textLayoutManager {
                manager.ensureLayout(for: manager.documentRange)
            }
            bitmap(of: view)
            if view.frame.height == height { break }
        }
    }

    /// Gives both views the height of their text where either has none.
    ///
    /// On macOS 15 a view outside a window loses its height when it is edited.
    /// `EditorScrollingTests` holds the view a reader types in to keeping it.
    private func restoreLostHeights(_ views: [MarkdownTextView]) {
        guard views.contains(where: { $0.frame.height == 0 }) else { return }
        for view in views {
            var bottom: CGFloat = 0
            view.textLayoutManager?.enumerateTextLayoutFragments(
                from: view.textLayoutManager?.documentRange.location, options: .ensuresLayout
            ) { fragment in
                bottom = max(bottom, fragment.layoutFragmentFrame.maxY)
                return true
            }
            XCTAssertGreaterThan(bottom, 0, "no text was laid out")
            view.setFrameSize(NSSize(
                width: view.frame.width,
                height: (bottom + 2 * view.textContainerInset.height).rounded(.up)))
        }
    }

    @discardableResult
    private func bitmap(of view: MarkdownTextView) -> NSBitmapImageRep? {
        let size = view.bounds.size
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * Self.scale).rounded(.up)),
            pixelsHigh: Int((size.height * Self.scale).rounded(.up)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// The rows of pixels, in points, where two drawings differ, or `nil` where
    /// they are the same.
    private func difference(
        between left: NSBitmapImageRep?, and right: NSBitmapImageRep?
    ) -> String? {
        guard let left, let right, let mine = left.bitmapData, let theirs = right.bitmapData,
            left.pixelsHigh == right.pixelsHigh, left.bytesPerRow == right.bytesPerRow
        else { return "not comparable" }
        let stride = left.bytesPerRow
        let rows = (0..<left.pixelsHigh).filter {
            memcmp(mine + $0 * stride, theirs + $0 * stride, stride) != 0
        }
        guard let first = rows.first, let last = rows.last else { return nil }
        let scale = CGFloat(left.pixelsHigh) / max(left.size.height, 1)
        return "\(rows.count) rows between y \(CGFloat(first) / scale) and \(CGFloat(last) / scale)"
    }

    /// Everything a fragment draws from that is not in the storage.
    private func fragments(of view: MarkdownTextView) -> [String] {
        guard let manager = view.textLayoutManager else { return [] }
        let start = manager.documentRange.location
        var out: [String] = []
        manager.enumerateTextLayoutFragments(from: start, options: .ensuresLayout) { fragment in
            guard let fragment = fragment as? MarkdownLayoutFragment,
                let element = fragment.textElement?.elementRange
            else { return true }
            let at = manager.offset(from: start, to: element.location)
            let end = manager.offset(from: start, to: element.endLocation)
            var line = "\(at)..<\(end) \(fragment.decoration) frame \(fragment.layoutFragmentFrame)"
            line += " label \(fragment.blockLabel ?? "-") marker \(fragment.listMarker ?? "-")"
            if let row = fragment.tableRow {
                line += " grid \(row.grid.offsets) \(row.grid.columns.map(\.width))"
                line += " height \(row.height) header \(row.isHeader) last \(row.isLast)"
                for cell in row.cells {
                    line += " [\(cell.height)"
                    line += " \(cell.lines.map { "\($0.x),\($0.baseline)" })"
                    line += " \(cell.pills.map(\.rect)) \(cell.formulas.map(\.rect))"
                    line += " \(cell.pictures.map(\.rect))]"
                }
            }
            out.append(line)
            return true
        }
        return out
    }

    private func pictureFragments(of view: MarkdownTextView) -> [MarkdownLayoutFragment] {
        guard let manager = view.textLayoutManager else { return [] }
        var out: [MarkdownLayoutFragment] = []
        manager.enumerateTextLayoutFragments(
            from: manager.documentRange.location, options: .ensuresLayout
        ) { fragment in
            if let fragment = fragment as? MarkdownLayoutFragment,
                fragment.decoration.rendered != nil
            {
                out.append(fragment)
            }
            return true
        }
        return out
    }

    /// Waits for the pictures drawn off the main actor, and for nothing else: a
    /// drawing that differs with no picture on its way is stale.
    private func waitForPictures(in views: [MarkdownTextView]) {
        let deadline = Date(timeIntervalSinceNow: 20)
        for view in views {
            var waited = false
            while pictureFragments(of: view).contains(where: \.renderPending), Date() < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
                waited = true
            }
            if waited { settle(view) }
        }
    }

    private func pictures(in view: MarkdownTextView) -> String {
        pictureFragments(of: view).map { fragment in
            let image = fragment.renderedContent?.cgImage
            let bytes = image?.dataProvider?.data as Data?
            return "[\(fragment.layoutFragmentFrame) pending \(fragment.renderPending)"
                + " size \(fragment.renderedContent?.size ?? .zero)"
                + " pixels \(image?.width ?? 0)x\(image?.height ?? 0)"
                + " bytes \(bytes.map { $0.reduce(5381) { ($0 &* 33) ^ Int($1) } } ?? 0)]"
        }.joined(separator: " ")
    }

    private func assertSameStorage(
        _ edited: MarkdownTextView, _ fresh: MarkdownTextView, _ message: String,
        file: StaticString, line: UInt
    ) {
        guard let left = edited.textStorage, let right = fresh.textStorage else {
            return XCTFail("\(message): no storage", file: file, line: line)
        }
        XCTAssertEqual(left.string, right.string, message, file: file, line: line)
        guard left.length == right.length, !left.isEqual(to: right) else { return }
        let text = left.string as NSString
        for index in 0..<left.length {
            let mine = left.attributes(at: index, effectiveRange: nil) as NSDictionary
            let theirs = right.attributes(at: index, effectiveRange: nil) as NSDictionary
            guard !mine.isEqual(theirs) else { continue }
            let near = text.substring(
                with: text.lineRange(for: NSRange(location: index, length: 0)))
            let keys = Set(mine.allKeys as? [NSAttributedString.Key] ?? [])
                .union(theirs.allKeys as? [NSAttributedString.Key] ?? [])
                .filter { !(mine[$0] as AnyObject).isEqual(theirs[$0]) }
            let detail = keys.map {
                "\($0.rawValue): \(mine[$0].map { "\($0)" } ?? "none") | \(theirs[$0].map { "\($0)" } ?? "none")"
            }
            return XCTFail(
                "\(message): stale styling at \(index) in \(near.debugDescription): \(detail)",
                file: file, line: line)
        }
    }

    /// - Parameter pixels: off where a check runs hundreds of times.
    private func assertMatchesFresh(
        _ view: MarkdownTextView, _ message: String, width: CGFloat = 620, pixels: Bool = true,
        theme: EditorTheme = .standard, directory: URL? = nil,
        appearance: NSAppearance.Name = .aqua, unfolding callout: Int? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        view.flushPendingParse()
        settle(view)
        let fresh = open(
            view.markdown, width: width, caret: view.selectedRange().location, theme: theme,
            directory: directory, appearance: appearance)
        if fresh.mode != view.mode {
            fresh.mode = view.mode
            settle(fresh)
        }
        if let callout {
            fresh.toggleCalloutFold(startingAt: callout)
            settle(fresh)
        }
        if view.selectedRange() != fresh.selectedRange() {
            // The edit left its caret inside syntax it collapsed, where no click
            // can put one. Compare the two with both carets at the top instead.
            for each in [view, fresh] {
                place(0, in: each)
                settle(each)
            }
        }
        assertSameStorage(view, fresh, message, file: file, line: line)

        // Without the last: TextKit gives the empty line that ends a file the
        // height of the typing attributes, which are the caret's and not the
        // document's.
        let mine = fragments(of: view).dropLast()
        let theirs = fragments(of: fresh).dropLast()
        XCTAssertEqual(mine.count, theirs.count, "\(message): fragments", file: file, line: line)
        for (left, right) in zip(mine, theirs) where left != right {
            XCTFail(
                "\(message): a stale fragment\n edited: \(left)\n  fresh: \(right)",
                file: file, line: line)
            break
        }
        if pixels {
            waitForPictures(in: [view, fresh])
            restoreLostHeights([view, fresh])
            XCTAssertEqual(view.bounds.size, fresh.bounds.size, message, file: file, line: line)
            if let where_ = difference(between: bitmap(of: view), and: bitmap(of: fresh)) {
                XCTFail(
                    """
                    \(message): the drawing differs, \(where_)
                     edited: \(pictures(in: view))
                      fresh: \(pictures(in: fresh))
                    """, file: file, line: line)
            }
        }
    }

    private func range(
        of needle: String, in view: MarkdownTextView, file: StaticString = #filePath,
        line: UInt = #line
    ) -> NSRange {
        let found = (view.markdown as NSString).range(of: needle)
        XCTAssertNotEqual(
            found.location, NSNotFound, "the fixture has no \(needle)", file: file, line: line)
        return found
    }

    /// Types `text` over `target` with the caret already there, as a reader does.
    private func type(_ text: String, over target: NSRange, in view: MarkdownTextView) {
        place(target.location, in: view)
        settle(view)
        view.insertText(text, replacementRange: target)
        view.flushPendingParse()
    }

    private func type(_ text: String, after needle: String, in view: MarkdownTextView) {
        type(text, over: NSRange(
            location: NSMaxRange(range(of: needle, in: view)), length: 0), in: view)
    }

    // MARK: - Fixture

    /// Two tables with nothing but a blank line between them, every inline
    /// construct a cell can hold, and one of each block below them, so that an
    /// edit near the top renumbers all of it.
    private static let source = """
        # Title

        Opening with **bold** and $x^2$.

        | Name | Value | Notes |
        |---|:---:|---:|
        | alpha | `one` | **strong** words |
        | beta | $a_1 + b$ | [link](https://example.com) |

        | Second | Table |
        |---|---|
        | left | ![dot](dot.png) |
        | [ref] | ==marked== #tag |

        - first
        - second
          - nested

        1. one
        2. two

        > quoted *text*
        > > deeper

        > [!NOTE]- Folded
        > hidden body

        ```swift
        let value = 1
        ```

        - [ ] open task
        - [x] done task

        Between <!-- a comment --> words.

        $$
        y = 2
        $$

        ---

        | Third | Last |
        |---|---|
        | x | y |

        Closing [[Wiki]] and [ref].

        [ref]: https://example.com/reference

        Last words.
        """

    // MARK: - Edits to a table

    func testEditsInAndAroundTablesMatchAFreshlyOpenedDocument() {
        let edits: [(String, (MarkdownTextView) -> Void)] = [
            ("a letter in a cell", { self.type("x", after: "| alp", in: $0) }),
            ("a longer word that moves the columns", {
                self.type(" considerably wider than before", after: "alpha", in: $0)
            }),
            ("a letter before the table", { self.type("x", after: "Opening", in: $0) }),
            ("a new paragraph before the table", {
                self.type("New words.\n\n", over: NSRange(
                    location: self.range(of: "| Name", in: $0).location, length: 0), in: $0)
            }),
            ("Return at the end of a row", {
                self.place(NSMaxRange(self.range(of: "**strong** words |", in: $0)), in: $0)
                self.settle($0)
                $0.insertNewline(nil)
            }),
            ("a row added", { self.type("\n| c | d | e |", after: "**strong** words |", in: $0) }),
            ("a last row added", {
                self.type("\n| g | h | i |", after: "(https://example.com) |", in: $0)
            }),
            ("a row removed", {
                self.type("", over: self.range(
                    of: "| alpha | `one` | **strong** words |\n", in: $0), in: $0)
            }),
            ("a column added", {
                self.type(" Extra |", after: "| Name | Value | Notes |", in: $0)
                self.type("---|", after: "|---|:---:|---:|", in: $0)
                self.type(" more |", after: "**strong** words |", in: $0)
            }),
            ("a column removed", {
                self.type("", over: self.range(of: " Notes |", in: $0), in: $0)
                self.type("", over: self.range(of: "---:|", in: $0), in: $0)
            }),
            ("a new alignment", {
                self.type(":---:|---:|:---|", over: self.range(of: "---|:---:|---:|", in: $0), in: $0)
            }),
            ("a delimiter row that no longer is one", {
                self.type("", over: self.range(of: "|---|:---:|---:|\n", in: $0), in: $0)
            }),
            ("a delimiter row broken and mended", {
                self.type("x", after: "|---|:---:", in: $0)
                self.settle($0)
                self.type("", over: self.range(of: "x|---:|", in: $0).prefix(1), in: $0)
            }),
            ("a pasted table", {
                self.type("| P | Q |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n\n", over: NSRange(
                    location: self.range(of: "| Second", in: $0).location, length: 0), in: $0)
            }),
            ("two tables joined", {
                self.type("", over: self.range(of: "com) |\n\n", in: $0).suffix(1), in: $0)
            }),
            ("a table split in two", {
                self.type("\n", over: NSRange(
                    location: self.range(of: "| beta", in: $0).location, length: 0), in: $0)
            }),
            ("a whole table deleted", {
                let from = self.range(of: "| Name", in: $0).location
                let to = self.range(of: "| Second", in: $0).location
                self.type("", over: NSRange(location: from, length: to - from), in: $0)
            }),
            ("math in a cell", { self.type(" + c^2", after: "$a_1 + b", in: $0) }),
            ("code in a cell", { self.type("two", after: "`one", in: $0) }),
            ("a link's destination in a cell", { self.type("/page", after: "(https://example.com", in: $0) }),
            ("an image's destination in a cell", {
                self.type("missing", over: self.range(of: "dot.png", in: $0).prefix(3), in: $0)
            }),
            ("the definition a cell refers to, removed", {
                self.type("", over: self.range(
                    of: "[ref]: https://example.com/reference\n", in: $0), in: $0)
            }),
        ]

        let directory = Self.directoryWithAnImage()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, edit) in edits {
            let view = open(Self.source, directory: directory)
            edit(view)
            assertMatchesFresh(view, name, directory: directory)
            // And drawn, once the caret has gone back to the top.
            place(0, in: view)
            assertMatchesFresh(view, "\(name), caret away", directory: directory)
        }
    }

    /// Letter after letter with the caret in the table, which restyles only the
    /// row it is typed into, and then the grid when the caret leaves.
    func testTypingOnInsideOneTableMatchesAFreshlyOpenedDocument() {
        var generator = SeededGenerator(seed: 0x7AB1E)
        let typed = ["x", "word ", "|", "`", "**", "$", "$z$", "\\", "[ref]", "<!-- c -->", ":", "-"]
        for seed in 0..<12 {
            let view = open(Self.source)
            for step in 0..<12 {
                guard let table = view.parsed.tables.randomElement(using: &generator) else {
                    break
                }
                let text = view.markdown as NSString
                let at = text.rangeOfComposedCharacterSequence(
                    at: Int.random(
                        in: table.range.location..<NSMaxRange(table.range), using: &generator)
                ).location
                if Int.random(in: 0..<4, using: &generator) == 0 {
                    type("", over: text.rangeOfComposedCharacterSequence(at: at), in: view)
                } else {
                    type(typed.randomElement(using: &generator)!, over: NSRange(
                        location: at, length: 0), in: view)
                }
                assertMatchesFresh(view, "seed \(seed) step \(step) at \(at)", pixels: false)
            }
            place(0, in: view)
            assertMatchesFresh(view, "seed \(seed), caret away")
        }
    }

    /// In source mode no table is drawn, so its rows never depend on each other;
    /// going back to live preview has to draw it from the text as it is now.
    func testEditingATableInSourceModeMatchesAFreshlyOpenedDocument() {
        let view = open(Self.source)
        view.mode = .source
        type("x", after: "| alp", in: view)
        assertMatchesFresh(view, "source mode")
        place(0, in: view)
        view.mode = .livePreview
        assertMatchesFresh(view, "back in live preview")
    }

    func testUndoAndRedoMatchAFreshlyOpenedDocument() async {
        let view = open(Self.source)
        let manager = UndoManager()
        let delegate = UndoingDelegate(manager)
        view.delegate = delegate
        for (text, needle) in [
            ("\n| c | d | e |", "**strong** words |"), ("x", "| alp"), ("Added.\n\n", "$x^2$.\n\n"),
        ] {
            manager.beginUndoGrouping()
            type(text, after: needle, in: view)
            manager.endUndoGrouping()
            assertMatchesFresh(view, "typed \(text.debugDescription)")
        }
        let edited = view.markdown
        for step in 0..<3 {
            XCTAssertTrue(manager.canUndo)
            manager.undo()
            await settleUndo(in: view)
            assertMatchesFresh(view, "undo \(step)")
        }
        XCTAssertEqual(view.markdown, Self.source)
        for step in 0..<3 {
            XCTAssertTrue(manager.canRedo)
            manager.redo()
            await settleUndo(in: view)
            assertMatchesFresh(view, "redo \(step)")
        }
        XCTAssertEqual(view.markdown, edited)
        withExtendedLifetime(delegate) {}
    }

    /// AppKit replays an undo straight into the storage, and the editor parses
    /// it a turn of the main actor later.
    private func settleUndo(in view: MarkdownTextView) async {
        for _ in 0..<50 where !view.hasSettledAfterTextChanges { await Task.yield() }
        await view.waitForPendingParse()
        XCTAssertTrue(view.hasSettledAfterTextChanges)
    }

    private final class UndoingDelegate: NSObject, NSTextViewDelegate {
        let manager: UndoManager
        init(_ manager: UndoManager) {
            manager.groupsByEvent = false
            self.manager = manager
        }
        func undoManager(for view: NSTextView) -> UndoManager? { manager }
    }

    // MARK: - Geometry and appearance after an edit

    func testAWidthChangeAfterAnEditMatchesAFreshlyOpenedDocument() {
        let view = open(Self.source)
        type("\n| wide words in a new row | d | e |", after: "**strong** words |", in: view)
        place(0, in: view)
        settle(view)
        for width in [420, 900, 300] as [CGFloat] {
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
            settle(view)
            assertMatchesFresh(view, "at \(width)pt", width: width, pixels: false)
        }
    }

    func testAThemeChangeAfterAnEditMatchesAFreshlyOpenedDocument() {
        let view = open(Self.source)
        type("\n| c | d | e |", after: "**strong** words |", in: view)
        place(0, in: view)
        settle(view)
        let larger = EditorTheme.standard.scaled(by: 1.5)
        view.theme = larger
        assertMatchesFresh(view, "larger theme", theme: larger)
    }

    func testAnAppearanceChangeAfterAnEditMatchesAFreshlyOpenedDocument() {
        let view = open(Self.source)
        type("\n| c | d | e |", after: "**strong** words |", in: view)
        place(0, in: view)
        settle(view)
        view.appearance = NSAppearance(named: .darkAqua)
        assertMatchesFresh(view, "dark", appearance: .darkAqua)
    }

    // MARK: - Blocks an edit changes without touching

    /// Column widths come from every row, so a cell that changes width moves the
    /// columns of rows the edit never reached.
    func testACellRestyledFromOutsideItsTableMovesEveryRow() {
        let source = """
            Opening.

            | A | B |
            |---|---|
            | plain | row |
            | [a cell that names a reference][ref] | end |
            | last | row |

            Between.

            [ref]: https://example.com/reference

            Last words.
            """
        let view = open(source)
        type("", over: range(of: "[ref]: https://example.com/reference\n", in: view), in: view)
        assertMatchesFresh(view, "definition removed")
        type("[ref]: other\n", after: "Between.\n\n", in: view)
        assertMatchesFresh(view, "definition restored")
    }

    /// CommonMark ends an HTML block at a blank line, so a table with blank lines
    /// between its rows is several blocks drawn as one. Typing its first tag
    /// changes how the later blocks are drawn and nothing about their parse.
    func testAnHTMLTableOpenedAboveItsRowsMatchesAFreshlyOpenedDocument() async {
        let rows = "<tr><td>one</td><td>two</td></tr>\n\n<tr><td>three</td></tr>\n\n</table>\n"
        for opening in ["<table>\n\n", "<table>\n<tr><td>zero</td></tr>\n\n"] {
            let view = open(
                "Opening.\n\n\(rows)\nAfter **it**.\n\n| a | b |\n|---|---|\n| c | d |\n")
            let start = range(of: "<tr>", in: view).location
            view.textStorage?.replaceCharacters(
                in: NSRange(location: start, length: 0), with: opening)
            await settleUndo(in: view)
            assertMatchesFresh(view, "opened with \(opening.debugDescription)")
            view.textStorage?.replaceCharacters(in: range(of: opening, in: view), with: "")
            await settleUndo(in: view)
            assertMatchesFresh(view, "closed again")
        }
    }

    /// Undo and other programs write to the storage with the caret elsewhere,
    /// so the block they change can be drawn while it changes.
    func testAnEditBehindTheCaretMatchesAFreshlyOpenedDocument() async {
        let html = "<table>\n<tr><td>one</td></tr>\n\n<tr><td>two</td></tr>\n</table>\n"
        let view = open("Opening.\n\n\(html)\n| a | b |\n|---|---|\n| c | d |\n\nAfter.\n")
        for (needle, text) in [
            ("two", "a much longer second row"), ("| c", "| a wider cell"),
            ("After", "New paragraph.\n\nAfter"),
        ] {
            view.textStorage?.replaceCharacters(in: range(of: needle, in: view), with: text)
            await settleUndo(in: view)
            assertMatchesFresh(view, "\(needle) replaced")
        }
    }

    /// An edit can arrive for a table the caret is not in, and bring the caret
    /// with it, so the table is drawn before it and source after it.
    func testAnEditThatBringsTheCaretIntoATableMatchesAFreshlyOpenedDocument() {
        for (needle, text) in [("alpha", " and wider"), ("| ref", "x"), ("| x", "yz")] {
            let view = open(Self.source.replacingOccurrences(of: "[ref] |", with: "ref |"))
            let end = NSMaxRange(range(of: needle, in: view))
            view.insertText(text, replacementRange: NSRange(location: end, length: 0))
            assertMatchesFresh(view, "\(text) after \(needle)")
            place(0, in: view)
            assertMatchesFresh(view, "\(text) after \(needle), caret away")
        }
    }

    // MARK: - Edits the parse has not caught up with

    /// A document past `asyncReparseByteThreshold` is parsed off the main actor,
    /// and the reader goes on typing and clicking while it is.
    private static let long: String = {
        var out = source + "\n\n"
        var section = 0
        while out.utf8.count < MarkdownTextView.asyncReparseByteThreshold + 4_096 {
            out += "## Part \(section)\n\nWords with **bold \(section)** and `code`, "
            out += "and a [link](page-\(section).md).\n\n"
            out += "| Name \(section) | Value |\n|---|---|\n| **one** | $x_\(section)$ |\n"
            out += "| two | three |\n\n- item **\(section)**\n- [ref]\n\n"
            section += 1
        }
        return out
    }()

    private func assertStorageMatchesFresh(
        _ view: MarkdownTextView, _ message: String, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let fresh = makeView()
        fresh.frame = view.frame
        fresh.setMarkdown(view.markdown)
        fresh.flushPendingParse()
        place(view.selectedRange().location, in: fresh)
        if fresh.selectedRange() != view.selectedRange() {
            for each in [view, fresh] { place(0, in: each) }
        }
        XCTAssertEqual(view.parsed, fresh.parsed, "\(message): the parse", file: file, line: line)
        assertSameStorage(view, fresh, message, file: file, line: line)
    }

    /// Letters that arrive while a parse is running cost what one letter does.
    func testABurstOfLettersRestylesOnlyTheirBlock() async {
        for needle in ["Words with", "| **one**", "- item **0"] {
            let view = makeView()
            view.setMarkdown(Self.long)
            await view.waitForPendingParse()
            place(NSMaxRange(range(of: needle, in: view)), in: view)
            for _ in 0..<4 { view.insertText("x|", replacementRange: view.selectedRange()) }
            XCTAssertFalse(view.hasSettledAfterTextChanges, "the parse was not in the way")
            await view.waitForPendingParse()
            XCTAssertLessThan(
                view.lastRestyleScope?.length ?? .max, 400, "typed four times after \(needle)")
            assertStorageMatchesFresh(view, "after \(needle)")
        }
    }

    /// A block added above moves every number up by one, so a click into the block
    /// above the caret's lands on the number the caret's block had.
    func testAClickIntoABlockWithTheOldBlocksNumberCollapsesTheOldBlock() async {
        let view = makeView()
        view.setMarkdown(Self.long)
        await view.waitForPendingParse()
        let heading = range(of: "## Part 5\n", in: view).location + 5
        let paragraph = range(of: "Words with **bold 5**", in: view).location + 3
        place(paragraph, in: view)
        let before = RevealPolicy.revealedBlocks(
            in: view.parsed, selection: view.selectedRange())
        let added = "New words.\n\n"
        view.insertText(added, replacementRange: NSRange(location: 0, length: 0))
        view.setSelectedRange(NSRange(location: heading + added.utf16.count, length: 0))
        XCTAssertFalse(view.hasSettledAfterTextChanges, "the parse was not in the way")
        await view.waitForPendingParse()
        XCTAssertEqual(
            RevealPolicy.revealedBlocks(in: view.parsed, selection: view.selectedRange()), before,
            "the fixture no longer gives the two blocks one number")
        assertStorageMatchesFresh(view, "clicked the block above")
    }

    /// Edits reach the parser in the order they were made. Two that keep the
    /// length look right to its drift check in either order, so one that was
    /// overtaken would be missing from the screen. Repeated, because which one
    /// arrives first was a race.
    func testEditsReachTheParserInTheOrderTheyWereMade() async {
        for attempt in 0..<40 {
            let view = makeView()
            view.setMarkdown(Self.long)
            await view.waitForPendingParse()
            let bold = range(of: "**bold 5**", in: view)
            let code = range(of: "`code`, and a [link](page-9.md)", in: view)
            view.insertText("xx", replacementRange: NSRange(location: bold.location, length: 2))
            view.insertText("x", replacementRange: NSRange(location: code.location, length: 1))
            await view.waitForPendingParse()
            let fresh = IncrementalDocument(
                text: view.markdown, extensions: view.resolvedSyntaxExtensions)
            guard view.parsed == fresh.parsed else {
                return XCTFail("attempt \(attempt): the parse is missing an edit")
            }
        }
    }

    /// A click while a parse is running waits for it. Answered from the old parse
    /// it would reveal the wrong text, and the whole file would be restyled to
    /// put that right.
    func testAClickWhileAParseIsRunningWaitsForIt() async {
        let view = makeView()
        view.setMarkdown(Self.long)
        await view.waitForPendingParse()
        place(range(of: "Words with **bold 5**", in: view).location + 3, in: view)
        let target = range(of: "Words with **bold 9**", in: view).location + 3
        let added = "New words.\n\n"
        view.insertText(added, replacementRange: NSRange(location: 0, length: 0))
        let restyles = view.restyleCount
        view.setSelectedRange(NSRange(location: target + added.utf16.count, length: 0))
        XCTAssertFalse(view.hasSettledAfterTextChanges, "the parse was not in the way")
        XCTAssertEqual(view.restyleCount, restyles, "restyled from the old parse")
        await view.waitForPendingParse()
        XCTAssertNotNil(view.lastRestyleScope, "the click made the whole file restyle")
        assertStorageMatchesFresh(view, "clicked four parts down")
    }

    /// What the last edit did says nothing about the one before it, whose parse
    /// was given up: a letter in plain prose moves offsets and no more, but the
    /// definition removed just before it was every `[ref]` in the document.
    func testAnEditWhoseParseWasGivenUpStillReachesWhatItChanged() async {
        let view = makeView()
        view.setMarkdown(Self.long)
        await view.waitForPendingParse()
        let prose = NSMaxRange(range(of: "Last wor", in: view))
        let links = view.parsed.spans.filter { $0.kind == .link }.count
        let shifted = view.parseStatistics.shifted
        view.insertText(
            "x", replacementRange: NSRange(
                location: range(of: "ref]: https://example.com/reference", in: view).location - 1,
                length: 0))
        view.insertText("d", replacementRange: NSRange(location: prose + 1, length: 0))
        XCTAssertFalse(view.hasSettledAfterTextChanges, "the parse was not in the way")
        await view.waitForPendingParse()
        XCTAssertLessThan(
            view.parsed.spans.filter { $0.kind == .link }.count, links - 50,
            "the fixture's links do not depend on the definition")
        XCTAssertGreaterThan(
            view.parseStatistics.shifted, shifted, "the letter was not taken for plain prose")
        assertStorageMatchesFresh(view, "a definition broken, then a letter")
    }

    /// A restyle while a file is still opening is made good when it has opened,
    /// and is not held against the first letter typed after that.
    func testAThemeChangedWhileAFileOpensDoesNotCostTheFirstLetter() async {
        let view = makeView()
        view.setMarkdown(Self.long)
        view.theme = EditorTheme.standard.scaled(by: 1.5)
        view.theme = .standard
        XCTAssertFalse(view.hasSettledAfterTextChanges, "the parse was not in the way")
        await view.waitForPendingParse()
        place(NSMaxRange(range(of: "Words with", in: view)), in: view)
        view.insertText("|", replacementRange: view.selectedRange())
        await view.waitForPendingParse()
        XCTAssertLessThan(view.lastRestyleScope?.length ?? .max, 400)
        assertStorageMatchesFresh(view, "typed after opening")
    }

    /// Anything that has to restyle while a parse is running does it from the old
    /// one, on text that has moved.
    func testAThemeChangedWhileAParseIsRunningLeavesNothingStale() async {
        let view = makeView()
        view.setMarkdown(Self.long)
        await view.waitForPendingParse()
        view.insertText("New words.\n\n", replacementRange: NSRange(location: 0, length: 0))
        view.insertText("- a\n", replacementRange: NSRange(location: 0, length: 0))
        view.theme = EditorTheme.standard.scaled(by: 1.5)
        view.theme = .standard
        XCTAssertFalse(view.hasSettledAfterTextChanges, "the parse was not in the way")
        await view.waitForPendingParse()
        assertStorageMatchesFresh(view, "theme changed")
    }

    func testBurstsOfTypingAndClickingMatchAFreshlyOpenedDocument() async {
        let typed = [
            "x", "y", " ", "\n\n", "**", "|", "New words.\n\n", "`", "| a | b |\n", "#", "",
        ]
        for seed in 0..<10 as Range<UInt64> {
            var generator = SeededGenerator(seed: 0xB0257 + seed)
            let view = makeView()
            view.frame = NSRect(x: 0, y: 0, width: 620, height: 900)
            view.setMarkdown(Self.long)
            await view.waitForPendingParse()
            for burst in 0..<8 {
                var log: [String] = []
                let near = Int.random(in: 0..<view.markdown.utf16.count - 400, using: &generator)
                for _ in 0..<Int.random(in: 2...4, using: &generator) {
                    let text = view.markdown as NSString
                    let at = text.rangeOfComposedCharacterSequence(
                        at: near + Int.random(in: 0..<300, using: &generator)
                    ).location
                    if Int.random(in: 0..<4, using: &generator) == 0 {
                        view.setSelectedRange(NSRange(location: at, length: 0))
                        log.append("click \(at)")
                        continue
                    }
                    let edit = typed.randomElement(using: &generator)!
                    let length = edit.isEmpty
                        ? min(Int.random(in: 1...12, using: &generator), text.length - at) : 0
                    view.insertText(edit, replacementRange: NSRange(location: at, length: length))
                    log.append("\(edit.debugDescription) at \(at) for \(length)")
                    if Bool.random(using: &generator) { await Task.yield() }
                }
                for _ in 0..<50 where !view.hasSettledAfterTextChanges { await Task.yield() }
                await view.waitForPendingParse()
                let failures = testRun?.totalFailureCount ?? 0
                assertStorageMatchesFresh(
                    view, "seed \(seed) burst \(burst) \(log.joined(separator: ", "))")
                if let run = testRun, run.totalFailureCount > failures { break }
            }
        }
    }

    /// A callout the reader clicked open is remembered by where it starts, and
    /// stays open when typing above moves it.
    func testTypingAboveACalloutTheReaderUnfoldedKeepsItOpen() {
        for typed in ["x", "New words.\n\n"] {
            // Farther from the edit than the text is long, so that the caret does
            // not land in the callout and reveal it.
            let view = open(
                "Opening words, and enough of them.\n\n> [!NOTE]- Folded\n> hidden **body**\n")
            view.toggleCalloutFold(startingAt: range(of: "> [!NOTE]", in: view).location)
            settle(view)
            type(typed, over: NSRange(location: 0, length: 0), in: view)
            let callout = range(of: "> [!NOTE]", in: view).location
            assertMatchesFresh(
                view, "typed \(typed.debugDescription)", unfolding: callout)
            // The next time the callout is restyled is when a forgotten fold
            // would close.
            place(callout + 3, in: view)
            settle(view)
            place(0, in: view)
            assertMatchesFresh(
                view, "typed \(typed.debugDescription), visited", unfolding: callout)
        }
    }

    // MARK: - Random edits

    func testRandomEditsMatchAFreshlyOpenedDocument() {
        let insertions = [
            "x", " ", "\n", "\n\n", "|", "| a | b |\n|---|---|\n| c | d |\n", "- item\n", "> ",
            "# ", "```\n", "$$\n", "**", "`", "---\n", "1. ", "    ", "<!--", "-->",
            "<table>\n", "<tr><td>cell</td></tr>\n\n", "</table>\n", "[ref]: other\n", "%%",
        ]
        seeds: for seed in 0..<40 as Range<UInt64> {
            let failures = testRun?.totalFailureCount ?? 0
            var generator = SeededGenerator(seed: 0x7AB1E + seed)
            let view = open(Self.source)
            for step in 0..<10 {
                let text = view.markdown as NSString
                let at = text.rangeOfComposedCharacterSequence(
                    at: Int.random(in: 0..<text.length, using: &generator)).location
                let edit: String
                var target = NSRange(location: at, length: 0)
                if Int.random(in: 0..<4, using: &generator) == 0 {
                    edit = ""
                    target.length = min(
                        Int.random(in: 1...30, using: &generator), text.length - at)
                } else {
                    edit = insertions.randomElement(using: &generator)!
                }
                let before = text as String
                type(edit, over: target, in: view)
                assertMatchesFresh(
                    view, "seed \(seed) step \(step) \(edit.debugDescription) at \(target)",
                    pixels: false)
                if let run = testRun, run.totalFailureCount > failures {
                    print("[fresh] seed \(seed) before the failing edit:\n\(before)\n[fresh] end")
                    continue seeds
                }
            }
        }
    }

    /// A directory holding `dot.png`, the picture the fixture's cell names.
    private static func directoryWithAnImage() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("markdev-fresh-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 12, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            for x in 0..<24 { for y in 0..<12 { rep?.setColor(.systemRed, atX: x, y: y) } }
            try rep?.representation(using: .png, properties: [:])?
                .write(to: directory.appendingPathComponent("dot.png"))
        } catch {
            XCTFail("could not write the image fixture: \(error)")
        }
        return directory
    }
}

extension NSRange {
    fileprivate func prefix(_ count: Int) -> NSRange {
        NSRange(location: location, length: Swift.min(count, length))
    }

    fileprivate func suffix(_ count: Int) -> NSRange {
        let kept = Swift.min(count, length)
        return NSRange(location: NSMaxRange(self) - kept, length: kept)
    }
}
