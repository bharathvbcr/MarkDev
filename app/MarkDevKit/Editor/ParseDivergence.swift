//
//  ParseDivergence.swift
//  MarkDevKit
//
//  Where two parses of one document, separated by a single edit, stop
//  agreeing — and therefore how much of the buffer has to be restyled.
//

import Foundation

/// The range an edit made stale.
///
/// # Why this is not simply "the block you typed in"
///
/// Attributes in `NSTextStorage` move with the text around them, so an element
/// of the parse that came through an edit unchanged is still styled correctly
/// afterwards, wherever it sits. What needs restyling is exactly what the two
/// parses disagree about — which is a question about the parse results, not
/// about the keystroke.
///
/// Each of the three lists is compared from both ends: leading elements as
/// they are, because an edit at offset `n` moves nothing before `n`; trailing
/// elements against their old selves shifted by the edit's length, because
/// that is what an edit does to every offset past it. What lies between the
/// two runs is what changed, and the scope reaches around the whole *extent*
/// of every element in it — elements nest, so a changed list can still hold
/// an item that matched, and stopping at that item would leave the rest of
/// the list wearing the old parse's styling. A list whose every element is
/// accounted for constrains nothing at all.
///
/// The result is one **contiguous** range rather than a union of element
/// ranges. The characters *between* elements — the newlines separating two
/// paragraphs — belong to no element, and a scope stitched together from
/// element ranges leaves them carrying the style of whatever used to surround
/// them.
///
/// # Why all three lists, and not just the blocks
///
/// Block structure catches the loud cases: an opening fence swallowing the
/// rest of the file, a heading demoted to a paragraph. It does not catch a
/// construct whose *meaning* changes with no change to any block — a link
/// reference definition added at the foot of a file turns `[foo]` into a link
/// a thousand lines above it, and nothing about the blocks moves. Comparing
/// the spans and markers as well makes the guarantee a simple one: **the scope
/// covers every element the two parses disagree about**, wherever it is.
///
/// Two things are drawn from more than the elements under them, and are looked
/// at as well: a block of rendered content, which can be several blocks of the
/// parse stitched together, and a table, whose every row is laid out in columns
/// that all of its rows decide.
enum ParseDivergence {
    /// How much of the parse can have changed.
    enum Depth {
        /// The core proved the edit could not change structure and only moved
        /// offsets — see `Document::apply` in `core/crates/markdev-md/src/incremental.rs`.
        /// The spans and markers are then the old ones with new numbers on
        /// them, by construction, so only the blocks are worth comparing.
        case offsetsOnly
        /// The document was reparsed. Anything, anywhere, may have changed.
        case reparsed
    }

    /// The range to restyle, in the post-edit document's coordinates.
    ///
    /// - Parameters:
    ///   - edited: the range the new text occupies, after the edit.
    ///   - delta: how much longer the document became.
    ///   - documentLength: the post-edit length, which the result is clamped to.
    ///   - renderedBefore: what each parse draws in place of its source.
    ///   - showsSource: whether the table at an index into both parses' blocks
    ///     was on screen as Markdown before the edit and still is. The default
    ///     says every table is drawn, which costs a wider scope, never a stale
    ///     one.
    static func restyleScope(
        from previous: ParsedDocument,
        to current: ParsedDocument,
        renderedBefore: RenderedBlocks = .none,
        renderedAfter: RenderedBlocks = .none,
        showsSource: (Int) -> Bool = { _ in false },
        edited: NSRange,
        delta: Int,
        documentLength: Int,
        depth: Depth
    ) -> NSRange {
        // The replaced range in the *old* document's coordinates.
        let editEndBefore = edited.location + edited.length - delta

        var lower = Int.max
        var upper = Int.min

        let grown = depth == .reparsed
            ? grownTable(from: previous, to: current, edited: edited, delta: delta) : nil
        let typedInto = grown.flatMap { showsSource($0) ? $0 : nil }

        /// Narrows the scope to include one list's disagreement, if it has any,
        /// and returns how many elements the two lists share at each end.
        ///
        /// `grown` is an element that holds the edit and is otherwise the same,
        /// where that alone is no reason to restyle what is inside it.
        @discardableResult
        func consider<Element: ParseElement>(
            _ old: [Element],
            _ new: [Element],
            grown: Int? = nil,
            _ matches: (Element, Element, Int) -> Bool
        ) -> (head: Int, tail: Int) {
            // Leading run: elements that end before the edit and came through
            // it unchanged. An edit at offset `n` moves no offset below `n`,
            // so these are compared as they are.
            var head = 0
            while head < old.count, head < new.count,
                head == grown
                    || (NSMaxRange(old[head].range) <= edited.location
                        && matches(old[head], new[head], 0))
            {
                head += 1
            }

            // Trailing run, from the far end back towards the edit.
            var tail = 0
            while head + tail < old.count, head + tail < new.count,
                old[old.count - 1 - tail].range.location >= editEndBefore,
                matches(old[old.count - 1 - tail], new[new.count - 1 - tail], delta)
            {
                tail += 1
            }

            // Every element accounted for: this list has no opinion.
            guard head + tail < old.count || head + tail < new.count else { return (head, tail) }

            // What is left in the middle is what changed, and the scope has to
            // reach around all of it — *extent*, not merely start offset.
            // Elements nest, so a divergent list can still hold an item the
            // trailing run matched; stopping at that item's start would leave
            // the rest of the list styled from the old parse.
            for element in new[head..<(new.count - tail)] {
                lower = min(lower, element.range.location)
                upper = max(upper, NSMaxRange(element.range))
            }
            // The old parse's divergent elements matter too: an element that
            // disappeared still leaves its text behind, and that text needs
            // restyling where it now sits. Both possible positions are taken,
            // since an element straddling the edit moves only its end.
            for element in old[head..<(old.count - tail)] {
                let range = element.range
                lower = min(lower, min(range.location, range.location + delta))
                upper = max(upper, max(NSMaxRange(range), NSMaxRange(range) + delta))
            }
            return (head, tail)
        }

        let blocks = consider(previous.blocks, current.blocks, grown: typedInto) {
            old, new, delta in
            matches(old, new, shiftedBy: delta)
        }
        if depth == .reparsed {
            consider(previous.spans, current.spans) { old, new, delta in
                matches(old, new, shiftedBy: delta, from: previous, to: current)
            }
            let added = current.blocks.count - previous.blocks.count
            let trailing = previous.blocks.count - blocks.tail
            consider(previous.markers, current.markers) { old, new, delta in
                // Where the marker's block is in the new parse. A block added or
                // removed renumbers every one after it, so comparing the numbers
                // themselves would call every later marker changed and restyle
                // the rest of the file for one new paragraph.
                let block: Int?
                if added == 0 || old.block < blocks.head {
                    block = old.block
                } else if old.block >= trailing {
                    block = old.block + added
                } else {
                    block = nil
                }
                return old.range.location + delta == new.range.location
                    && old.range.length == new.range.length
                    && block == new.block
            }
            // Typing `<table>` above rows that were HTML blocks already draws
            // them all as one table, without changing a thing about their parse.
            consider(renderedBefore.entries, renderedAfter.entries) { old, new, delta in
                old.range.location + delta == new.range.location
                    && old.range.length == new.range.length
                    && old.content == new.content
            }
        }

        guard lower <= upper else { return edited }
        let start = max(0, min(lower, documentLength))
        let end = min(max(upper, start), documentLength)
        let scope = NSUnionRange(edited, NSRange(location: start, length: end - start))
        guard depth == .reparsed, typedInto == nil else { return scope }
        return coveringWholeTables(scope, in: current)
    }

    /// The table an edit was made in, as an index into both parses' blocks, if
    /// the edit left it the same table with the same rows and cells.
    ///
    /// A table's length changes with every letter typed into it, and restyling it
    /// whole for that costs what the table is long: 500 ms a letter in 10,000
    /// rows. While its Markdown is on screen a row is styled from nothing but
    /// itself, so the row is enough. Not so for a table that is drawn, whose
    /// columns every row shares, or one that gained or lost a row, which can move
    /// the edge that marks the last one.
    private static func grownTable(
        from previous: ParsedDocument, to current: ParsedDocument, edited: NSRange, delta: Int
    ) -> Int? {
        guard previous.blocks.count == current.blocks.count, edited.location > 0 else { return nil }
        let before = NSRange(location: edited.location - 1, length: 1)
        let index = previous.blockIndices(overlapping: before).first {
            previous.blocks[$0].kind == .table
                && NSIntersectionRange(previous.blocks[$0].range, before).length > 0
        }
        guard let index else { return nil }
        let old = previous.blocks[index]
        let new = current.blocks[index]
        guard NSMaxRange(old.range) >= edited.location + edited.length - delta,
            new.range.location == old.range.location,
            new.range.length == old.range.length + delta,
            new.kind == old.kind, new.depth == old.depth, new.data == old.data,
            new.info == old.info
        else { return nil }
        return index
    }

    /// `scope`, reaching around the whole of a table it begins or ends in.
    ///
    /// A column is as wide as its widest cell, and a row keeps the columns it was
    /// laid out with. A cell restyled from outside its table — its link lost the
    /// definition it named — can therefore move the columns of rows that did not
    /// change at all.
    private static func coveringWholeTables(
        _ scope: NSRange, in document: ParsedDocument
    ) -> NSRange {
        guard scope.length > 0 else { return scope }
        var whole = scope
        for edge in [scope.location, NSMaxRange(scope) - 1] {
            if let table = document.table(containing: NSRange(location: edge, length: 1)) {
                whole = NSUnionRange(whole, table.range)
            }
        }
        return whole
    }

    // MARK: - Matching

    private static func matches(
        _ old: BlockDescriptor, _ new: BlockDescriptor, shiftedBy delta: Int
    ) -> Bool {
        old.range.location + delta == new.range.location
            && old.range.length == new.range.length
            && old.kind == new.kind
            && old.depth == new.depth
            && old.data == new.data
            && old.info == new.info
    }

    private static func matches(
        _ old: StyleSpan,
        _ new: StyleSpan,
        shiftedBy delta: Int,
        from previous: ParsedDocument,
        to current: ParsedDocument
    ) -> Bool {
        guard old.range.location + delta == new.range.location,
            old.range.length == new.range.length,
            old.kind == new.kind,
            old.depth == new.depth
        else { return false }

        switch old.kind {
        case .link, .wikiLink, .image, .footnoteReference:
            // `data` indexes the parse's own string table, which is renumbered
            // whenever a link anywhere in the document appears or disappears.
            // Two spans with the same number can point at different notes, so
            // compare what it points at rather than the number.
            return previous.target(for: old) == current.target(for: new)
        default:
            return old.data == new.data
        }
    }
}

/// One element of a parse result, positioned in the document.
protocol ParseElement {
    var range: NSRange { get }
}

extension RenderedBlocks.Entry: ParseElement {}
extension BlockDescriptor: ParseElement {}
extension StyleSpan: ParseElement {}
extension SyntaxMarker: ParseElement {}
