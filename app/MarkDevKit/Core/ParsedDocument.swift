//
//  ParsedDocument.swift
//  MarkDevKit
//
//  Swift-side owner of a Rust parse result.
//

import Foundation

#if canImport(CMarkDev)
    import CMarkDev
#endif

/// The parsed form of one Markdown document: ordered spans, syntax markers,
/// and block descriptors, ready to become text attributes and layout fragments.
///
/// # Why this copies out of Rust
///
/// The FFI hands back borrowed pointers valid only until `md_free`. Rather
/// than propagate that lifetime rule into every call site, this type copies
/// the arrays once and frees the handle immediately.
///
/// The copy is a `memcpy` of plain-old-data structs — the expensive part of
/// the boundary was always the *number* of calls, not the bytes, and that is
/// already down to one call per parse. In exchange the type becomes a plain
/// value holder that is trivially `Sendable`, which matters under Swift 6
/// strict concurrency because parsing runs off the main actor and the result
/// is applied on it.
public struct ParsedDocument: Sendable, Equatable {
    public let spans: [StyleSpan]
    public let markers: [SyntaxMarker]
    public let blocks: [BlockDescriptor]
    /// Interned strings referenced by link-like spans' `data`.
    public let strings: [String]

    /// The parse's GFM tables, in document order.
    ///
    /// Built once here rather than filtered by each asker: the layout delegate
    /// asks "which table is this row in" once per row fragment, and scanning
    /// every block to answer it is the quadratic this codebase has paid for
    /// four times. Tables neither nest nor overlap, so the array is sorted by
    /// start offset and disjoint — searchable.
    public let tables: [BlockDescriptor]

    /// The parse's table header rows, in document order.
    ///
    /// Kept apart from ``tables`` because "is this row the header" has to be
    /// answered against *the row's own table*: taking the document's first
    /// `.tableHead` shaded only the first table's header and left every later
    /// one looking like body rows.
    private let tableHeads: [BlockDescriptor]

    /// The parse's non-prose leaf blocks (code, mermaid, math, frontmatter),
    /// sorted by start offset and disjoint. Used by the editing engine so
    /// key handlers never mistake literal code syntax for Markdown lists or
    /// blockquotes.
    private let codeBlocks: [BlockDescriptor]

    /// Every `.list` and `.listItem` block in document order, precomputed once
    /// per parse so styling does not re-filter `blocks` on every pass.
    public let listBlocks: [BlockDescriptor]

    /// Indices into ``blocks`` of those that can hide more than their markers:
    /// table rows, frontmatter and foldable callouts, in document order. Built
    /// once per parse because ``HiddenRanges`` asks on every keystroke and fold.
    let collapsibleBlocks: [Int]

    /// Top-level blocks (those no other block contains), sorted by start offset
    /// and disjoint. Precomputed once per parse so `applyBlockSpacing` slices
    /// only blocks intersecting `scope` in O(log N + K) time.
    public let topLevelBlocks: [BlockDescriptor]

    /// Prefix maximum for the full block array so `blockIndices(overlapping:)`
    /// can widen backwards over enclosing container blocks in O(log N + K).
    private let blockPrefixMaxEnd: [Int]

    /// The parse's task markers (`- [x]`), sorted and disjoint.
    ///
    /// The fragment delegate asks "does an item start on this line" once per
    /// fragment; see ``tables`` for why the answer is searched, not scanned.
    private let taskMarkerSpans: [StyleSpan]

    /// Inline formulae, sorted and disjoint.
    ///
    /// Styling asks for these on every caret-driven restyle. Keeping the
    /// index with the parse avoids filtering every emphasis/link/code span in
    /// a large document just to find the usually tiny formula set.
    public let inlineMathSpans: [StyleSpan]

    /// Inline HTML in document order, the only spans that can be a comment.
    let inlineHTMLSpans: [StyleSpan]

    /// `prefixMaxEnd[i]` is the maximum end of `markers[0..<i]`.
    ///
    /// `markerIndices(overlapping:)` widens backwards using this so a long
    /// marker (a callout's `[!IMPORTANT]`, a link definition) is not skipped
    /// because a short marker sits between it and the probe.
    private let markerPrefixMaxEnd: [Int]

    /// Prefix maximum for the full span array. Unlike task/math subsets,
    /// general Markdown spans can nest and overlap, so start-only binary
    /// search is insufficient when a short inner span follows a long outer
    /// span.
    private let spanPrefixMaxEnd: [Int]

    /// Every `.blockQuote` in document order, with how many quotes deep each
    /// one sits (itself included) and the index of the nearest quote around
    /// it, or -1. Built once per parse so `quoteDepth(of:)` is a binary
    /// search, not a scan of every block per block styled and per fragment
    /// laid out — the quadratic `document.blocks` has already cost once.
    private let quotes: [BlockDescriptor]
    private let quoteDepths: [Int]
    private let quoteParents: [Int]

    /// Every list item, blockquote and callout in document order, with the
    /// index of the nearest one around each, or -1. Return asks "is this line
    /// inside a list or a quote" on every keystroke, so it is a binary search
    /// and a walk up the nesting, never a scan of `blocks`.
    private let continuableContainers: [BlockDescriptor]
    private let continuableParents: [Int]

    /// An empty result, used for empty documents and as a safe fallback when
    /// the source cannot be parsed.
    public static let empty = ParsedDocument(spans: [], markers: [], blocks: [])

    public init(
        spans: [StyleSpan],
        markers: [SyntaxMarker],
        blocks: [BlockDescriptor],
        strings: [String] = []
    ) {
        self.spans = spans
        self.markers = markers
        self.blocks = blocks
        self.strings = strings

        var tables: [BlockDescriptor] = []
        var heads: [BlockDescriptor] = []
        var codeBlocks: [BlockDescriptor] = []
        var listBlocks: [BlockDescriptor] = []
        var collapsible: [Int] = []
        for (index, block) in blocks.enumerated() {
            switch block.kind {
            case .table:
                tables.append(block)
            case .tableHead:
                heads.append(block)
                collapsible.append(index)
            case .tableRow:
                collapsible.append(index)
            case .callout:
                if (block.calloutFold ?? .fixed) != .fixed { collapsible.append(index) }
            case .codeBlock, .mermaidBlock, .mathBlock, .frontmatter:
                codeBlocks.append(block)
                if block.kind == .frontmatter { collapsible.append(index) }
            case .list, .listItem:
                listBlocks.append(block)
            default:
                break
            }
        }
        self.tables = tables
        self.tableHeads = heads
        self.codeBlocks = codeBlocks
        self.listBlocks = listBlocks
        self.collapsibleBlocks = collapsible
        self.topLevelBlocks = Self.computeTopLevelBlocks(blocks)
        self.blockPrefixMaxEnd = Self.prefixMaximumEnds(blocks)
        self.taskMarkerSpans = spans.filter { $0.kind == .taskMarker }
        self.inlineMathSpans = spans.filter { $0.kind == .inlineMath }
        self.inlineHTMLSpans = spans.filter { $0.kind == .inlineHTML }

        self.markerPrefixMaxEnd = Self.prefixMaximumEnds(markers)
        self.spanPrefixMaxEnd = Self.prefixMaximumEnds(spans)

        let quoteIndex = Self.nestingIndex(of: blocks) { $0 == .blockQuote }
        var depths: [Int] = []
        depths.reserveCapacity(quoteIndex.parents.count)
        for parent in quoteIndex.parents {
            depths.append(parent < 0 ? 1 : depths[parent] + 1)
        }
        self.quotes = quoteIndex.entries
        self.quoteDepths = depths
        self.quoteParents = quoteIndex.parents

        let continuable = Self.nestingIndex(of: blocks) {
            $0 == .listItem || $0 == .blockQuote || $0 == .callout
        }
        self.continuableContainers = continuable.entries
        self.continuableParents = continuable.parents
    }

    /// The blocks of the chosen kinds, in document order, each with the index
    /// of the nearest chosen block around it (or -1).
    ///
    /// `blocks` is a pre-order walk, so a container always precedes the
    /// containers inside it, and the ones still open form a stack.
    private static func nestingIndex(
        of blocks: [BlockDescriptor], including include: (BlockKind) -> Bool
    ) -> (entries: [BlockDescriptor], parents: [Int]) {
        var entries: [BlockDescriptor] = []
        var parents: [Int] = []
        var open: [Int] = []
        for block in blocks where include(block.kind) {
            while let top = open.last, !contains(entries[top].range, block.range) {
                open.removeLast()
            }
            parents.append(open.last ?? -1)
            entries.append(block)
            open.append(entries.count - 1)
        }
        return (entries, parents)
    }

    /// The innermost list item, blockquote or callout intersecting `range`.
    ///
    /// Containers nest, so every one that reaches `range` is the last
    /// container starting before `range` ends or one of its ancestors: one
    /// binary search, then a walk no longer than the nesting itself.
    public func listOrQuote(intersecting range: NSRange) -> BlockDescriptor? {
        guard let rangeEnd = Self.checkedEnd(of: range) else { return nil }
        let probeEnd = max(rangeEnd, range.location + 1)
        var low = 0
        var high = continuableContainers.count
        while low < high {
            let mid = (low + high) / 2
            if continuableContainers[mid].range.location < probeEnd {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var index = low - 1
        while index >= 0 {
            let candidate = continuableContainers[index]
            if let end = Self.checkedEnd(of: candidate.range), end > range.location {
                return candidate
            }
            index = continuableParents[index]
        }
        return nil
    }

    /// How many blockquotes enclose `range` — `range` itself counted when it
    /// is one. Other containers (lists, callouts) do not add depth.
    ///
    /// Every quote containing `range` starts at or before it, so each is the
    /// last quote starting there or one of its ancestors: one binary search,
    /// then a walk up a chain no longer than the nesting itself.
    public func quoteDepth(of range: NSRange) -> Int {
        var low = 0
        var high = quotes.count
        while low < high {
            let mid = (low + high) / 2
            if quotes[mid].range.location <= range.location { low = mid + 1 } else { high = mid }
        }
        var index = low - 1
        while index >= 0, !Self.contains(quotes[index].range, range) {
            index = quoteParents[index]
        }
        return index >= 0 ? quoteDepths[index] : 0
    }

    private static func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
        guard let outerEnd = checkedEnd(of: outer), let innerEnd = checkedEnd(of: inner) else {
            return false
        }
        return outer.location <= inner.location && outerEnd >= innerEnd
    }

    /// The GFM table containing `range`, found by binary search.
    ///
    /// Tables are disjoint as well as sorted — a table never contains
    /// another — so the first candidate whose end lies past `range.location`
    /// is the only one that can intersect it.
    public func table(containing range: NSRange) -> BlockDescriptor? {
        Self.firstIntersecting(tables, range)
    }

    /// The code, mermaid, math, or frontmatter block containing `range`,
    /// found by binary search.
    public func codeBlock(containing range: NSRange) -> BlockDescriptor? {
        Self.firstIntersecting(codeBlocks, range)
    }

    /// The header row belonging to `table`.
    ///
    /// Scoped to the table's own extent rather than taken from the head of the
    /// document: with two tables on a page, the second's header answers for
    /// itself.
    func tableHead(ofTable table: BlockDescriptor) -> BlockDescriptor? {
        Self.firstIntersecting(tableHeads, table.range)
    }

    /// The `- [x]` marker overlapping `range`, found by binary search.
    func taskMarker(overlapping range: NSRange) -> StyleSpan? {
        Self.firstIntersecting(taskMarkerSpans, range)
    }

    /// The first entry of a sorted, disjoint array that intersects `range`.
    private static func firstIntersecting<T: RangedValue>(
        _ entries: [T], _ range: NSRange
    ) -> T? {
        guard !entries.isEmpty, let rangeEnd = checkedEnd(of: range) else { return nil }
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if (checkedEnd(of: entries[mid].range) ?? 0) <= range.location {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < entries.count,
            let entryEnd = checkedEnd(of: entries[low].range),
            entries[low].range.location < rangeEnd,
            entryEnd > range.location
        else { return nil }
        return entries[low]
    }

    /// The markers overlapping `range`, as an index range into ``markers``.
    ///
    /// The core sorts markers by start offset (`core/crates/markdev-md/src/parse.rs`), and the
    /// incremental parser's shift preserves that order, so the window can be
    /// found by binary search. Callers that ask this per block — the code-fence
    /// highlighter does — would otherwise scan every marker in the document for
    /// every block, which is the quadratic shape this codebase has already been
    /// bitten by once; see the ``HiddenRanges`` note on `covers`.
    ///
    /// Markers are *not* guaranteed disjoint: a blockquote re-marks its `>`
    /// prefixes over the gap rule's own marker. The search therefore widens
    /// backwards over any earlier marker whose end reaches into `range`, using
    /// a prefix-max-end table so a long run (`[!IMPORTANT]`, a link definition)
    /// is not skipped because a short marker sits between it and the probe.
    public func markerIndices(overlapping range: NSRange) -> Range<Int> {
        Self.overlapWindow(markers, prefixMaximumEnds: markerPrefixMaxEnd, range: range)
    }

    /// The spans that can overlap `range`, as an index window into ``spans``.
    ///
    /// The window may include a non-overlapping nested neighbour between two
    /// matches; callers already inspect the returned ranges. Its important
    /// guarantee is that an earlier long span is never missed merely because
    /// a later short span ends before the query begins.
    public func spanIndices(overlapping range: NSRange) -> Range<Int> {
        Self.overlapWindow(spans, prefixMaximumEnds: spanPrefixMaxEnd, range: range)
    }

    /// The blocks that can overlap `range`, as an index window into ``blocks``.
    public func blockIndices(overlapping range: NSRange) -> Range<Int> {
        Self.overlapWindow(blocks, prefixMaximumEnds: blockPrefixMaxEnd, range: range)
    }

    /// The top-level blocks overlapping `range`, as an index window into
    /// ``topLevelBlocks``.
    public func topLevelBlockIndices(overlapping range: NSRange) -> Range<Int> {
        Self.disjointOverlapWindow(topLevelBlocks, range: range)
    }

    /// The inline math spans overlapping `range`, as an index window into
    /// ``inlineMathSpans``.
    public func inlineMathSpanIndices(overlapping range: NSRange) -> Range<Int> {
        Self.disjointOverlapWindow(inlineMathSpans, range: range)
    }

    /// The non-prose leaf blocks (code, mermaid, math, frontmatter) overlapping
    /// `range`.
    func codeBlocksOverlapping(_ range: NSRange) -> ArraySlice<BlockDescriptor> {
        codeBlocks[Self.disjointOverlapWindow(codeBlocks, range: range)]
    }

    /// The first block starting at `location` (optionally matching `kind`),
    /// found by binary search in O(log N) time.
    public func block(startingAt location: Int, kind: BlockKind? = nil) -> BlockDescriptor? {
        guard !blocks.isEmpty, location >= 0 else { return nil }
        var low = 0
        var high = blocks.count
        while low < high {
            let mid = low + (high - low) / 2
            if blocks[mid].range.location < location {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var index = low
        while index < blocks.count, blocks[index].range.location == location {
            if kind == nil || blocks[index].kind == kind {
                return blocks[index]
            }
            index += 1
        }
        return nil
    }

    /// The destination a link-like span points at.
    ///
    /// For a wikilink this is the raw target as written — `Note`,
    /// `folder/Note`, or `Note#Heading` — which is what the vault index
    /// resolves. The span itself covers only the *display* text, so an
    /// aliased `[[Target|shown]]` cannot be read back from the document.
    public func target(for span: StyleSpan) -> String? {
        switch span.kind {
        case .link, .wikiLink, .image, .footnoteReference:
            guard span.data != StyleSpan.noInfo else { return nil }
            let index = Int(span.data)
            return strings.indices.contains(index) ? strings[index] : nil
        default:
            return nil
        }
    }

    fileprivate static func checkedEnd(of range: NSRange) -> Int? {
        guard range.location >= 0, range.length >= 0 else { return nil }
        let (end, overflow) = range.location.addingReportingOverflow(range.length)
        return overflow ? nil : end
    }

    private static func prefixMaximumEnds<T: RangedValue>(_ entries: [T]) -> [Int] {
        var running = 0
        var prefix: [Int] = []
        prefix.reserveCapacity(entries.count + 1)
        prefix.append(0)
        for entry in entries {
            // Invalid manually-constructed ranges must not trap. FFI-created
            // documents reject them before initialization.
            running = max(running, checkedEnd(of: entry.range) ?? Int.max)
            prefix.append(running)
        }
        return prefix
    }

    private static func overlapWindow<T: RangedValue>(
        _ entries: [T], prefixMaximumEnds: [Int], range: NSRange
    ) -> Range<Int> {
        guard range.length > 0, !entries.isEmpty, let end = checkedEnd(of: range) else {
            return 0..<0
        }

        var upper = entries.count
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].range.location >= end {
                upper = mid
                high = mid
            } else {
                low = mid + 1
            }
        }

        var lower = upper
        low = 0
        high = upper
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].range.location >= range.location {
                lower = mid
                high = mid
            } else {
                low = mid + 1
            }
        }
        while lower > 0, prefixMaximumEnds[lower] > range.location {
            lower -= 1
        }
        return lower..<upper
    }

    /// Exact index window into a sorted, disjoint `RangedValue` array for
    /// entries overlapping `range`, in O(log N) time.
    private static func disjointOverlapWindow<T: RangedValue>(
        _ entries: [T], range: NSRange
    ) -> Range<Int> {
        guard range.length > 0, !entries.isEmpty, let end = checkedEnd(of: range) else {
            return 0..<0
        }

        // First entry whose end is strictly greater than `range.location`.
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if (checkedEnd(of: entries[mid].range) ?? 0) <= range.location {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let lower = low

        // First entry whose start is at or past `end`.
        low = lower
        high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].range.location < end {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return lower..<low
    }

    /// The blocks no other block contains, in document order.
    ///
    /// At a shared start the parent is the longest block: a List and its first
    /// ListItem open at the same offset, so taking the widest block keeps items
    /// nested under their list.
    private static func computeTopLevelBlocks(_ blocks: [BlockDescriptor]) -> [BlockDescriptor] {
        var result: [BlockDescriptor] = []
        var end = Int.min
        var index = 0
        while index < blocks.count {
            let block = blocks[index]
            index += 1
            guard block.range.length > 0, block.range.location >= end else { continue }
            var best = block
            while index < blocks.count, blocks[index].range.location == best.range.location {
                if blocks[index].range.length > best.range.length {
                    best = blocks[index]
                }
                index += 1
            }
            result.append(best)
            end = checkedEnd(of: best.range) ?? Int.max
        }
        return result
    }
}

/// A checked parse distinguishes a valid document with no structure from a
/// resource or ABI refusal. Callers that can surface degradation should use
/// this result rather than equating both cases with ``ParsedDocument/empty``.
public enum ParsedDocumentParseOutcome: Sendable, Equatable {
    case parsed(ParsedDocument)
    case rejected
}

extension SyntaxMarker: RangedValue {}

extension ParsedDocument {
    /// Parses `source` via the bounded Rust ABI with explicit syntax extensions.
    public static func parseChecked(
        _ source: String,
        extensions: MarkdownSyntaxExtensions = .obsidianVault
    ) -> ParsedDocumentParseOutcome {
        #if canImport(CMarkDev)
            guard MarkdownReadLimits.acceptedDocumentByteCount(source) != nil else {
                return .rejected
            }
            let utf16Count = (source as NSString).length
            guard UInt32(exactly: utf16Count) != nil else {
                return .rejected
            }

            var utf8 = Array(source.utf8)
            var options = MDParseOptions(extensions: extensions.rawValue, _reserved: 0)
            guard let handle = withUnsafePointer(to: &options, { optionsPtr in
                utf8.withUnsafeMutableBufferPointer { buffer in
                    md_parse(buffer.baseAddress, UInt(buffer.count), optionsPtr)
                }
            }) else {
                return .rejected
            }
            defer { md_free(handle) }
            guard let parsed = MarkdownBridge.parse(handle, documentLength: utf16Count) else {
                return .rejected
            }
            return .parsed(parsed)
        #else
            return .rejected
        #endif
    }

    /// Parses `source` by resolving `dialectPolicy` against `vaultRoot`.
    public static func parseChecked(
        _ source: String,
        dialectPolicy: MarkdownDialectPolicy,
        vaultRoot: URL? = nil,
        fileAccess: MarkdownFileAccess = .unrestricted
    ) -> ParsedDocumentParseOutcome {
        parseChecked(
            source,
            extensions: dialectPolicy.resolve(vaultRoot: vaultRoot, fileAccess: fileAccess)
        )
    }

    /// Compatibility surface for renderers whose safe refusal is plain source.
    /// A rejected parse returns ``empty`` so authored text remains visible;
    /// callers that report status must use ``parseChecked(_:extensions:)``.
    public static func parse(
        _ source: String,
        extensions: MarkdownSyntaxExtensions = .obsidianVault
    ) -> ParsedDocument {
        switch parseChecked(source, extensions: extensions) {
        case .parsed(let document): document
        case .rejected: .empty
        }
    }

    /// Parses `source` by resolving `dialectPolicy` against `vaultRoot`.
    public static func parse(
        _ source: String,
        dialectPolicy: MarkdownDialectPolicy,
        vaultRoot: URL? = nil,
        fileAccess: MarkdownFileAccess = .unrestricted
    ) -> ParsedDocument {
        parse(
            source,
            extensions: dialectPolicy.resolve(vaultRoot: vaultRoot, fileAccess: fileAccess)
        )
    }
}

extension StyleSpan {
    /// Sentinel value in ``data`` indicating that a span's destination string
    /// was omitted (for example, an oversized base64 data URI or URL).
    #if canImport(CMarkDev)
        public static let noInfo: UInt32 = MDNO_INFO
    #else
        public static let noInfo: UInt32 = UInt32.max
    #endif
}

/// Structured reason the Rust parser refused a document or incremental edit.
///
/// Raw values mirror `MDPARSE_ERROR_*` from `core/src/ffi.rs` (ABI v4).
public enum ParseError: UInt8, Equatable, Sendable, Error {
    case sourceTooLarge = 1
    case tooManyEvents = 2
    case tooDeep = 3
    case tooManyRecords = 4
    case tooManyStrings = 5
    case stringTooLong = 6
    case tooManyStringBytes = 7
    case interiorNul = 8
    case invalidInput = 9

    /// Decodes a raw `MDPARSE_ERROR_*` code returned by the C FFI.
    public init(ffiCode: UInt8) {
        self = ParseError(rawValue: ffiCode) ?? .invalidInput
    }

    /// Whether a valid UTF-8 document within the 16 MiB size cap that triggers
    /// this error should open in editable plain-text fallback mode instead of
    /// leaving the editor blank.
    public var supportsPlainTextFallback: Bool {
        switch self {
        case .sourceTooLarge, .invalidInput:
            return false
        case .tooManyEvents, .tooDeep, .tooManyRecords, .tooManyStrings, .stringTooLong,
            .tooManyStringBytes, .interiorNul:
            return true
        }
    }

    /// Concise banner copy naming the exact parser limit that paused live preview.
    public var fallbackBannerMessage: String {
        switch self {
        case .tooDeep:
            return "Live preview paused: nesting exceeds 256 levels. Editing in plain text until resolved."
        case .interiorNul:
            return "Live preview paused: document contains a NUL byte. Editing in plain text until resolved."
        case .tooManyRecords:
            return "Live preview paused: document exceeds 1,000,000 structural records. Editing in plain text until resolved."
        case .tooManyEvents:
            return "Live preview paused: document exceeds 2,000,000 parser events. Editing in plain text until resolved."
        case .tooManyStrings:
            return "Live preview paused: document exceeds 65,536 interned strings. Editing in plain text until resolved."
        case .stringTooLong:
            return "Live preview paused: a syntax token exceeds 4 KiB. Editing in plain text until resolved."
        case .tooManyStringBytes:
            return "Live preview paused: interned syntax strings exceed 4 MiB. Editing in plain text until resolved."
        case .sourceTooLarge:
            return "This document exceeds the 16 MiB size limit."
        case .invalidInput:
            return "Live preview paused: document could not be parsed. Editing in plain text until resolved."
        }
    }

    /// The alert shown when a document is refused outright rather than opened
    /// in plain text — past the byte limit, or on a surface that cannot fall
    /// back. Each reason is named: telling a reader a 3 KB note with a NUL
    /// byte "exceeds the 16 MiB editing limit" sends them looking for a size
    /// problem they do not have.
    public var documentRefusalMessage: String {
        let lead = "This document could not be opened because"
        switch self {
        case .sourceTooLarge:
            return "\(lead) it exceeds MarkDev's 16 MiB editing limit."
        case .interiorNul:
            return "\(lead) it contains a NUL byte, which Markdown text cannot hold."
        case .tooDeep:
            return "\(lead) its nesting exceeds 256 levels."
        case .tooManyRecords:
            return "\(lead) it exceeds 1,000,000 structural records."
        case .tooManyEvents:
            return "\(lead) it exceeds 2,000,000 parser events."
        case .tooManyStrings:
            return "\(lead) it exceeds 65,536 interned syntax strings."
        case .stringTooLong:
            return "\(lead) a syntax token in it exceeds 4 KiB."
        case .tooManyStringBytes:
            return "\(lead) its interned syntax strings exceed 4 MiB."
        case .invalidInput:
            return "\(lead) MarkDev could not read it as Markdown text."
        }
    }

    /// Detailed guidance shown in the non-blocking banner's Learn more popover.
    public var fallbackHelpText: String {
        switch self {
        case .tooDeep:
            return "MarkDev enforces a maximum nesting depth of 256 levels for blockquotes, lists, and inline constructs. Reduce the nesting depth and Live Preview will resume automatically."
        case .interiorNul:
            return "Markdown text cannot contain NUL (\\0) bytes during live parsing. Remove the NUL character and Live Preview will resume automatically."
        case .tooManyRecords:
            return "MarkDev caps combined blocks, style spans, and syntax markers at 1,000,000 records per document. Simplify or split the document and Live Preview will resume automatically."
        case .tooManyEvents:
            return "MarkDev caps parser events at 2,000,000 per document. Simplify or split the document and Live Preview will resume automatically."
        case .tooManyStrings:
            return "MarkDev caps distinct interned syntax strings at 65,536 per document. Reduce repeated syntax labels and Live Preview will resume automatically."
        case .stringTooLong:
            return "MarkDev caps individual interned syntax strings (such as code fence languages and callout titles) at 4 KiB. Shorten the token and Live Preview will resume automatically."
        case .tooManyStringBytes:
            return "MarkDev caps total interned syntax strings at 4 MiB per document. Reduce syntax metadata size and Live Preview will resume automatically."
        case .sourceTooLarge:
            return "MarkDev edits UTF-8 Markdown files up to 16 MiB."
        case .invalidInput:
            return "Edit the document back within MarkDev's parser limits and Live Preview will resume automatically."
        }
    }
}

#if canImport(CMarkDev)

    /// Asserts the Rust library matches the ABI this build expects.
    ///
    /// A mismatch means `libmarkdev.a` is stale relative to the Swift code,
    /// which would otherwise surface as subtly wrong text ranges rather than
    /// as an error. Failing at startup makes that a build problem, not a
    /// debugging mystery.
    public enum MarkDevCore {
        public static let expectedABIVersion: UInt32 = 5

        public static var actualABIVersion: UInt32 { md_abi_version() }

        public static var isABICompatible: Bool {
            actualABIVersion == expectedABIVersion
        }

        /// Checks whether `vaultRoot` directly contains `.obsidian` using the
        /// shared bounded Rust helper (never walking above `vaultRoot`).
        public static func detectObsidianVault(
            vaultRoot: URL?,
            fileAccess: MarkdownFileAccess = .unrestricted
        ) -> Bool {
            guard let vaultRoot, BoundedRegularFileReader.hasLocalFileAuthority(vaultRoot) else {
                return false
            }
            let pathBytes = Array(vaultRoot.standardizedFileURL.path.utf8)
            return pathBytes.withUnsafeBufferPointer { buffer in
                md_detect_obsidian_vault(
                    buffer.baseAddress, UInt(buffer.count), fileAccess.rawValue)
            }
        }

        /// Traps on mismatch. Call once at launch.
        public static func verifyABI(file: StaticString = #file, line: UInt = #line) {
            precondition(
                isABICompatible,
                """
                libmarkdev ABI mismatch: Swift expects \(expectedABIVersion), \
                library reports \(actualABIVersion). Rebuild the Rust core \
                (`just build-core`).
                """,
                file: file,
                line: line
            )
        }
    }

    /// Converts the C structs the core hands back into Swift values.
    ///
    /// Shared by the one-shot parse and the incremental document so the two
    /// can never disagree about how a `MDStyleSpan` becomes a `StyleSpan`.
    enum MarkdownBridge {
        private static let maximumRecords = Int(MDMAX_STRUCTURAL_RECORDS)
        private static let maximumStrings = Int(MDMAX_INTERNED_STRINGS)
        private static let maximumStringBytes = Int(MDMAX_INTERNED_STRING_BYTES)
        private static let maximumTotalStringBytes = Int(MDMAX_TOTAL_STRING_BYTES)
        private static let maximumNesting = UInt16(MDMAX_PARSE_NESTING)

        static func parse(_ handle: OpaquePointer, documentLength: Int) -> ParsedDocument? {
            var spanCount: UInt = 0
            let spanBase = md_spans(handle, &spanCount)
            var markerCount: UInt = 0
            let markerBase = md_markers(handle, &markerCount)
            var blockCount: UInt = 0
            let blockBase = md_blocks(handle, &blockCount)
            return decode(
                documentLength: documentLength,
                spanBase: spanBase,
                spanCount: spanCount,
                markerBase: markerBase,
                markerCount: markerCount,
                blockBase: blockBase,
                blockCount: blockCount,
                stringCount: md_string_count(handle),
                stringAt: { index, length in md_string(handle, index, length) }
            )
        }

        static func document(_ handle: OpaquePointer, documentLength: Int) -> ParsedDocument? {
            var spanCount: UInt = 0
            let spanBase = md_document_spans(handle, &spanCount)
            var markerCount: UInt = 0
            let markerBase = md_document_markers(handle, &markerCount)
            var blockCount: UInt = 0
            let blockBase = md_document_blocks(handle, &blockCount)
            return decode(
                documentLength: documentLength,
                spanBase: spanBase,
                spanCount: spanCount,
                markerBase: markerBase,
                markerCount: markerCount,
                blockBase: blockBase,
                blockCount: blockCount,
                stringCount: md_document_string_count(handle),
                stringAt: { index, length in md_document_string(handle, index, length) }
            )
        }

        private static func decode(
            documentLength: Int,
            spanBase: UnsafePointer<MDStyleSpan>?,
            spanCount rawSpanCount: UInt,
            markerBase: UnsafePointer<MDSyntaxMarker>?,
            markerCount rawMarkerCount: UInt,
            blockBase: UnsafePointer<MDBlockDescriptor>?,
            blockCount rawBlockCount: UInt,
            stringCount rawStringCount: UInt,
            stringAt: (UInt32, UnsafeMutablePointer<UInt>) -> UnsafePointer<UInt8>?
        ) -> ParsedDocument? {
            guard documentLength >= 0,
                let spanCount = acceptedCount(rawSpanCount, maximum: maximumRecords),
                let markerCount = acceptedCount(rawMarkerCount, maximum: maximumRecords),
                let blockCount = acceptedCount(rawBlockCount, maximum: maximumRecords),
                let firstTotal = checkedAdd(spanCount, markerCount),
                let recordTotal = checkedAdd(firstTotal, blockCount),
                recordTotal <= maximumRecords,
                let strings = strings(count: rawStringCount, at: stringAt),
                let spans = spans(
                    spanBase,
                    count: spanCount,
                    documentLength: documentLength,
                    stringCount: strings.count),
                let blocks = blocks(
                    blockBase,
                    count: blockCount,
                    documentLength: documentLength,
                    strings: strings),
                let markers = markers(
                    markerBase,
                    count: markerCount,
                    documentLength: documentLength,
                    blockCount: blocks.count)
            else { return nil }

            return ParsedDocument(
                spans: spans,
                markers: markers,
                blocks: blocks,
                strings: strings)
        }

        static func acceptedCount(_ raw: UInt, maximum: Int) -> Int? {
            guard let count = Int(exactly: raw), count <= maximum else { return nil }
            return count
        }

        private static func checkedAdd(_ left: Int, _ right: Int) -> Int? {
            let (sum, overflow) = left.addingReportingOverflow(right)
            return overflow ? nil : sum
        }

        private static func strings(
            count rawCount: UInt,
            at stringAt: (UInt32, UnsafeMutablePointer<UInt>) -> UnsafePointer<UInt8>?
        ) -> [String]? {
            guard let count = acceptedCount(rawCount, maximum: maximumStrings) else { return nil }
            var result: [String] = []
            result.reserveCapacity(count)
            var totalBytes = 0
            for index in 0..<count {
                guard let rawIndex = UInt32(exactly: index) else { return nil }
                var rawLength: UInt = 0
                guard let base = stringAt(rawIndex, &rawLength),
                    let length = acceptedCount(rawLength, maximum: maximumStringBytes),
                    let nextTotal = checkedAdd(totalBytes, length),
                    nextTotal <= maximumTotalStringBytes,
                    let string = String(
                        bytes: UnsafeBufferPointer(start: base, count: length),
                        encoding: .utf8)
                else { return nil }
                result.append(string)
                totalBytes = nextTotal
            }
            return result
        }

        private static func spans(
            _ base: UnsafePointer<MDStyleSpan>?,
            count: Int,
            documentLength: Int,
            stringCount: Int
        ) -> [StyleSpan]? {
            guard count == 0 || base != nil else { return nil }
            guard let base else { return [] }
            var result: [StyleSpan] = []
            result.reserveCapacity(count)
            for raw in UnsafeBufferPointer(start: base, count: count) {
                guard let kind = SpanKind(rawValue: raw.kind),
                    raw.depth <= maximumNesting,
                    let range = range(start: raw.start, end: raw.end, limit: documentLength)
                else { return nil }
                if kind == .link || kind == .image {
                    guard raw.data == MDNO_INFO || UInt64(raw.data) < UInt64(stringCount) else {
                        return nil
                    }
                } else if kind == .wikiLink || kind == .footnoteReference {
                    guard UInt64(raw.data) < UInt64(stringCount) else { return nil }
                }
                result.append(
                    StyleSpan(range: range, kind: kind, depth: raw.depth, data: raw.data))
            }
            guard isSortedByStartThenEnd(result) else { return nil }
            return result
        }

        private static func markers(
            _ base: UnsafePointer<MDSyntaxMarker>?,
            count: Int,
            documentLength: Int,
            blockCount: Int
        ) -> [SyntaxMarker]? {
            guard count == 0 || base != nil else { return nil }
            guard let base else { return [] }
            var result: [SyntaxMarker] = []
            result.reserveCapacity(count)
            for raw in UnsafeBufferPointer(start: base, count: count) {
                guard let range = range(start: raw.start, end: raw.end, limit: documentLength),
                    let block = Int(exactly: raw.block),
                    block >= 0,
                    block < blockCount
                else { return nil }
                result.append(SyntaxMarker(range: range, block: block))
            }
            guard isSortedByStartThenEnd(result) else { return nil }
            return result
        }

        private static func blocks(
            _ base: UnsafePointer<MDBlockDescriptor>?,
            count: Int,
            documentLength: Int,
            strings: [String]
        ) -> [BlockDescriptor]? {
            guard count == 0 || base != nil else { return nil }
            guard let base else { return [] }
            var result: [BlockDescriptor] = []
            result.reserveCapacity(count)
            for raw in UnsafeBufferPointer(start: base, count: count) {
                guard let kind = BlockKind(rawValue: raw.kind),
                    raw.depth <= maximumNesting,
                    let range = range(start: raw.start, end: raw.end, limit: documentLength)
                else { return nil }
                let info: String?
                if raw.info == MDNO_INFO {
                    info = nil
                } else {
                    guard let index = Int(exactly: raw.info), strings.indices.contains(index) else {
                        return nil
                    }
                    info = strings[index]
                }
                result.append(
                    BlockDescriptor(
                        range: range,
                        kind: kind,
                        depth: raw.depth,
                        data: raw.data,
                        info: info))
            }
            guard isSortedByStart(result) else { return nil }
            return result
        }

        private static func range(start: UInt32, end: UInt32, limit: Int) -> NSRange? {
            guard end >= start,
                let location = Int(exactly: start),
                let upper = Int(exactly: end),
                upper <= limit
            else { return nil }
            return NSRange(location: location, length: upper - location)
        }

        /// Spans and markers only.
        ///
        /// `core/crates/markdev-md/src/parse.rs` sorts both explicitly by `(start, end)`
        /// before handing them over, so the tie-break is part of their
        /// contract and worth asserting.
        private static func isSortedByStartThenEnd<T: RangedValue>(_ values: [T]) -> Bool {
            zip(values, values.dropFirst()).allSatisfy { left, right in
                left.range.location < right.range.location
                    || (left.range.location == right.range.location
                        && (ParsedDocument.checkedEnd(of: left.range) ?? Int.max)
                            <= (ParsedDocument.checkedEnd(of: right.range) ?? Int.max))
            }
        }

        /// Blocks, which are **not** sorted by `(start, end)` and must not be.
        ///
        /// The core never sorts `blocks` at all: a descriptor is pushed when
        /// its construct *opens*, so the array is a pre-order walk in which a
        /// container precedes its contents. At a shared start that puts the
        /// wider parent first — `list(0, 22)` ahead of `listItem(0, 7)` — and
        /// its end is therefore the *larger* of the two, the exact opposite of
        /// the span ordering.
        ///
        /// Asserting the span rule here rejected every nested construct in the
        /// language. An ordered list, a table, a task list and a display
        /// formula each failed the check, `decode` returned nil, and
        /// `setMarkdown` refused the document and left the editor **blank** —
        /// a silent, total failure for ordinary notes. A single-item list
        /// passed only by coincidence, its one child ending exactly where its
        /// parent does.
        ///
        /// Pre-order is load-bearing elsewhere (a container's contents are the
        /// contiguous slice that follows it), so the fix belongs here rather
        /// than in a sort upstream. What the binary searches actually require
        /// is this and nothing more: starts never go backwards.
        /// `prefixMaximumEnds` exists precisely because the ends do not rise
        /// with them. The stronger nesting property is pinned in the core, in
        /// `core/tests/incremental.rs`, where a violation fails a test instead
        /// of blanking a reader's document.
        private static func isSortedByStart<T: RangedValue>(_ values: [T]) -> Bool {
            zip(values, values.dropFirst()).allSatisfy { left, right in
                left.range.location <= right.range.location
            }
        }
    }

#endif
