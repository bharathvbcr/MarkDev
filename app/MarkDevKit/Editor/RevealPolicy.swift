//
//  RevealPolicy.swift
//  MarkDevKit
//
//  Decides which syntax is visible for a given caret position.
//

import Foundation

/// How much Markdown syntax the editor shows.
///
/// Backed by stable string names rather than ordinals because the chosen mode
/// is written to user defaults: an integer raw value would silently change
/// meaning if a case were ever inserted, quietly switching someone into a
/// different mode after an update.
public enum EditorMode: String, Codable, Sendable, CaseIterable {
    /// Syntax is hidden except in the block holding the caret. The default.
    case livePreview
    /// All syntax visible — plain Markdown editing.
    case source
    /// All syntax hidden, nothing editable.
    case reading
}

/// Works out which blocks reveal their syntax, and which markers may be
/// hidden at all.
///
/// Revealing is per *block*, not per marker. If markers uncovered themselves
/// one at a time as the caret crossed them, text would shift under the cursor
/// mid-keystroke; revealing the whole construct at once keeps the line stable
/// while it is being edited.
public enum RevealPolicy {
    /// Indices into `document.blocks` whose syntax should be visible.
    public static func revealedBlocks(
        in document: ParsedDocument,
        selection: NSRange,
        mode: EditorMode = .livePreview
    ) -> Set<Int> {
        switch mode {
        case .source:
            return Set(document.blocks.indices)
        case .reading:
            return []
        case .livePreview:
            // A character wider at each end: a caret touching a block's edge
            // reveals it, and the window holds only what overlaps.
            let (end, overflow) = selection.location.addingReportingOverflow(selection.length)
            guard selection.location >= 0, selection.length >= 0, !overflow, end < Int.max
            else { return [] }
            let start = max(selection.location - 1, 0)
            let window = document.blockIndices(
                overlapping: NSRange(location: start, length: end + 1 - start))
            let revealed = window.filter {
                intersects(block: document.blocks[$0].range, selection: selection)
            }
            return expandingTables(Set(revealed), in: document)
        }
    }

    /// Whether what is revealed depends on where the caret is.
    ///
    /// Only live preview answers per position. Source reveals every block and
    /// reading reveals none, so in both the set is decided by the mode alone:
    /// no caret movement and no edit can change it, and the difference between
    /// two of them is always empty.
    ///
    /// The editor caches the reveal set to work out which blocks have to be
    /// restyled when it changes. Asking a mode that cannot change it is not
    /// merely wasted work — see ``MarkdownTextView/reparse(edit:)``, where the
    /// two answers are compared as *ranges*, and a set covering every block
    /// produces two arrays that disagree wherever an edit lands on a block
    /// boundary. The union of both then reaches the whole document.
    public static func revealFollowsCaret(_ mode: EditorMode) -> Bool {
        mode == .livePreview
    }

    /// Reveals every block of a table any part of which is revealed.
    ///
    /// A table is one construct, not a stack of independent rows. Its rows are
    /// drawn against columns solved across all of them, so revealing a single
    /// row leaves the reader with one line of raw pipes — laid out to a width
    /// nothing else shares — between rows that still agree with each other,
    /// while the rows around it show their cell text with the pipes hidden and
    /// no alignment at all. Caret in the table means the whole table is
    /// Markdown; caret out of it means the whole table is a grid.
    ///
    /// Costs nothing for a document whose caret is not in a table, which is
    /// almost every keystroke.
    private static func expandingTables(
        _ revealed: Set<Int>, in document: ParsedDocument
    ) -> Set<Int> {
        var expanded = revealed
        for index in revealed where document.blocks[index].kind == .table {
            let table = document.blocks[index].range
            for inside in document.blockIndices(overlapping: table)
            where NSIntersectionRange(document.blocks[inside].range, table).length > 0 {
                expanded.insert(inside)
            }
        }
        return expanded
    }

    /// A caret sitting exactly on a block boundary counts as inside it, so
    /// typing at the end of a heading keeps its `# ` visible instead of
    /// having the prefix vanish on the last character.
    private static func intersects(block: NSRange, selection: NSRange) -> Bool {
        let blockEnd = block.location + block.length
        if selection.length == 0 {
            return selection.location >= block.location && selection.location <= blockEnd
        }
        let selectionEnd = selection.location + selection.length
        return selection.location < blockEnd && selectionEnd > block.location
    }

    /// Ranges whose *entire* text is replaced by rendered content.
    ///
    /// Unlike a marker, the whole block goes: a formula's source is replaced
    /// by the typeset formula, not merely stripped of its `$$`. These hide
    /// only while the caret is elsewhere — the source has to come back to be
    /// edited, which is the same bargain live preview makes everywhere else.
    public static func blocksRenderedAsContent(
        in document: ParsedDocument,
        revealed: Set<Int>
    ) -> [NSRange] {
        // Table rows included: a row's cells are drawn in place of its
        // source, exactly as a formula's are. `revealed` already carries the
        // rule that a table reveals whole — see `expandingTables`.
        var ranges: [NSRange] = []
        for (index, block) in document.blocks.enumerated() {
            switch block.kind {
            case .mathBlock, .mermaidBlock, .tableRow, .tableHead, .frontmatter:
                guard !revealed.contains(index) else { continue }
            default:
                continue
            }
            ranges.append(block.range)
        }
        return ranges
    }

    /// Ranges that must stay visible because hiding them would destroy
    /// information no drawn stand-in replaces yet.
    ///
    /// Both `- [x]` and `---` are *entirely* syntax: unlike `**`, nothing is
    /// left behind once they are hidden. They may only be hidden because the
    /// layout fragment now draws a checkbox and a horizontal line in their
    /// place — hiding them with nothing drawn would read as data loss.
    ///
    /// Kept as a hook rather than deleted: any future construct that is all
    /// syntax has to earn its drawn replacement the same way.
    public static func markersRequiringReplacement(in document: ParsedDocument) -> [NSRange] {
        []
    }
}

extension HiddenRanges {
    /// The markers to collapse, given a selection and mode.
    ///
    /// Combines the two independent reasons a marker stays visible: its block
    /// holds the caret, or it has no drawn replacement yet.
    /// - Parameter isEditing: whether the editor has keyboard focus. An
    ///   unfocused editor reveals nothing: syntax appears because the caret is
    ///   somewhere, and with no caret in play showing it makes a note look
    ///   like raw source the moment it opens.
    /// - Parameter rendered: the blocks drawn as content rather than as their
    ///   own source, which collapse *whole* rather than marker by marker. The
    ///   default of ``RenderedBlocks/none`` means nothing is drawn in any
    ///   block's place, so nothing collapses on that account — a caller who
    ///   omits it gets every source shown, never a block hidden with nothing
    ///   standing in for it.
    public init(
        document: ParsedDocument,
        selection: NSRange,
        mode: EditorMode = .livePreview,
        isEditing: Bool = true,
        rendered: RenderedBlocks = .none,
        text: NSString? = nil,
        calloutToggles: Set<Int> = [],
        failedBlockToggles: Set<Int> = []
    ) {
        guard mode != .source else {
            self.init(merging: [])
            return
        }

        let effectiveMode: EditorMode = isEditing ? mode : .reading
        let revealed = RevealPolicy.revealedBlocks(
            in: document, selection: selection, mode: effectiveMode)

        // An IndexSet, not an array scan: checking each marker against every
        // protected range is quadratic, and a long task list has thousands of
        // both.
        var protected = IndexSet()
        for range in RevealPolicy.markersRequiringReplacement(in: document)
        where range.length > 0 {
            protected.insert(integersIn: range.location..<(range.location + range.length))
        }

        // Rendered blocks and table rows hide entirely, not just their delimiters.
        let tableRows: [NSRange] = document.blocks.enumerated().compactMap { index, block in
            guard (block.kind == .tableRow || block.kind == .tableHead) && !revealed.contains(index) else {
                return nil
            }
            return block.range
        }
        let frontmatter: [NSRange] = document.blocks.enumerated().compactMap { index, block in
            guard block.kind == .frontmatter, !revealed.contains(index) else { return nil }
            return block.range
        }
        let comments: [NSRange]
        if let text {
            comments = Self.inlineHTMLComments(in: document, revealed: revealed, text: text)
        } else {
            comments = []
        }
        // A `> [!note]-` callout folds to its title line until the caret
        // enters it, as Obsidian's does. Clicking its title strip flips it
        // (`calloutToggles`), which is also how reading mode unfolds one.
        let folded: [NSRange]
        if let text {
            folded = Self.foldedCalloutBodies(
                in: document, revealed: revealed, text: text, toggles: calloutToggles)
        } else {
            folded = []
        }
        // The caret is passed only while reveal follows it. Reading mode
        // keeps a table drawn with the caret sitting in it; the blank lines
        // between its rows are not a block, so the range check is the only
        // thing that sees a caret parked on one of them.
        let caret = RevealPolicy.revealFollowsCaret(effectiveMode) ? selection : nil
        let replaced =
            rendered.collapsedRanges(
                revealed: revealed, selection: caret, excludingLocations: failedBlockToggles)
            + tableRows + frontmatter + comments + folded

        let hideable = document.markers.lazy
            .filter { !revealed.contains($0.block) }
            .map(\.range)
            .filter { candidate in
                candidate.length > 0
                    && !protected.intersects(
                        integersIn: candidate.location..<(candidate.location + candidate.length))
            }

        self.init(
            merging: Array(hideable) + replaced,
            // Only the explicit read-only surface may make an authored blank
            // separator non-clickable. An unfocused live editor borrows
            // reading reveal policy, but it must restore an ordinary line as
            // soon as the writer clicks back into it.
            compactsReplacedBlockSeparators: mode == .reading)
    }

    /// The body of every folded callout the caret is not in: from the end of
    /// its title line to its last character, so the callout draws as one
    /// labelled line and the text after it keeps its own line.
    static func foldedCalloutBodies(
        in document: ParsedDocument, revealed: Set<Int>, text: NSString,
        toggles: Set<Int> = []
    ) -> [NSRange] {
        document.blocks.enumerated().compactMap { index, block -> NSRange? in
            let fold = block.calloutFold ?? .fixed
            let folded =
                fold != .fixed && (fold == .collapsed) != toggles.contains(block.range.location)
            guard block.kind == .callout, folded,
                !revealed.contains(index),
                block.range.location >= 0, block.range.length > 0,
                NSMaxRange(block.range) <= text.length
            else { return nil }
            let header = text.lineRange(for: NSRange(location: block.range.location, length: 0))
            let start = NSMaxRange(HiddenRanges.contentRange(of: header, in: text))
            var end = NSMaxRange(block.range)
            while end > start {
                let character = text.character(at: end - 1)
                guard character == 0x0A || character == 0x0D else { break }
                end -= 1
            }
            return end > start ? NSRange(location: start, length: end - start) : nil
        }
    }

    /// Inline `<!-- … -->` spans, hidden the same way a comment *block* is.
    ///
    /// A comment in a sentence is still a comment. The block that holds the
    /// caret keeps it, so it can be edited; everywhere else it vanishes.
    private static func inlineHTMLComments(
        in document: ParsedDocument, revealed: Set<Int>, text: NSString
    ) -> [NSRange] {
        document.spans.compactMap { span -> NSRange? in
            guard span.kind == .inlineHTML, span.range.length > 0,
                span.range.location + span.range.length <= text.length
            else { return nil }
            if let block = innermostBlock(containing: span.range, in: document),
                revealed.contains(block)
            {
                return nil
            }
            let body = text.substring(with: span.range)
            return HTMLComment.parse(body) ? span.range : nil
        }
    }

    private static func innermostBlock(containing range: NSRange, in document: ParsedDocument)
        -> Int?
    {
        document.blocks.enumerated()
            .filter {
                NSIntersectionRange($0.element.range, range).length > 0
                    || NSLocationInRange(range.location, $0.element.range)
            }
            .min { $0.element.range.length < $1.element.range.length }?
            .offset
    }
}
