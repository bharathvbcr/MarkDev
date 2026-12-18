//
//  MarkdownModel.swift
//  MarkDevKit
//
//  Swift-native mirrors of the flat model in core/crates/markdev-md/src/model.rs.
//

import Foundation

/// Anything carrying a UTF-16 range that can be searched as a sorted,
/// disjoint array.
protocol RangedValue {
    var range: NSRange { get }
}

extension StyleSpan: RangedValue {}
extension BlockDescriptor: RangedValue {}

/// An inline construct carrying character attributes.
///
/// Raw values are the FFI contract shared with `SpanKind` in
/// `core/crates/markdev-md/src/model.rs` — append cases, never renumber them.
public enum SpanKind: UInt16, Sendable, CaseIterable {
    case emphasis = 0
    case strong = 1
    case strikethrough = 2
    case superscript = 3
    case `subscript` = 4
    case inlineCode = 5
    case link = 6
    case wikiLink = 7
    case image = 8
    case inlineMath = 9
    case heading = 10
    case taskMarker = 11
    case footnoteReference = 12
    case tag = 13
    case highlight = 14
    case inlineHTML = 15
    /// Obsidian `%%comment%%`, delimiters included. Its whole range is also
    /// emitted as markers, so it collapses whenever its block is not revealed.
    case comment = 16
    /// Obsidian inline footnote `^[text]`; the span covers `text`.
    case inlineFootnote = 17
}

/// A block construct that maps to a custom `NSTextLayoutFragment`.
///
/// Raw values mirror `BlockKind` in `core/crates/markdev-md/src/model.rs`.
public enum BlockKind: UInt16, Sendable, CaseIterable {
    case paragraph = 0
    case heading = 1
    case codeBlock = 2
    case mermaidBlock = 3
    case mathBlock = 4
    case table = 5
    case tableHead = 6
    case tableRow = 7
    case tableCell = 8
    case blockQuote = 9
    case callout = 10
    case list = 11
    case listItem = 12
    case rule = 13
    case frontmatter = 14
    case footnoteDefinition = 15
    case htmlBlock = 16
    case definitionList = 17
    case definitionListTitle = 18
    case definitionListDefinition = 19
    case linkReferenceDefinition = 20
}

/// How a table column's cells sit in their column.
///
/// Mirrors `TableAlignment` in `core/crates/markdev-md/src/model.rs`, packed into a
/// `tableCell` block's `data` alongside the column index.
public enum TableAlignment: UInt32, Sendable, CaseIterable {
    /// No `:` in the delimiter row. Lays out left, but stays distinct from an
    /// explicit `:---` so the source can be round-tripped unchanged.
    case auto = 0
    case left = 1
    case center = 2
    case right = 3

    /// Bits of a cell's `data` given over to alignment.
    static let bits: UInt32 = 2
    static let mask: UInt32 = (1 << bits) - 1
}

/// Callout flavour, carried in the low byte of a callout block's `data`.
///
/// Mirrors `CalloutKind` in `core/crates/markdev-md/src/model.rs`: GitHub's five alerts,
/// then Obsidian's built-in types. Aliases (`summary`, `faq`, `error`, …) and
/// custom types are mapped by the parser; append cases, never renumber.
public enum CalloutKind: UInt32, Sendable, CaseIterable {
    case note = 0
    case tip = 1
    case important = 2
    case warning = 3
    case caution = 4
    case abstract = 5
    case info = 6
    case todo = 7
    case success = 8
    case question = 9
    case failure = 10
    case danger = 11
    case bug = 12
    case example = 13
    case quote = 14

    /// Bits of a callout's `data` holding its kind.
    static let mask: UInt32 = 0xFF
    /// Shift of the callout's fold state within `data`.
    static let foldShift: UInt32 = 8
}

/// Whether an Obsidian callout can fold, and how it starts.
public enum CalloutFold: UInt32, Sendable {
    /// `> [!note]` — always open.
    case fixed = 0
    /// `> [!note]+` — foldable, starts open.
    case expanded = 1
    /// `> [!note]-` — foldable, starts folded.
    case collapsed = 2
}

/// An inline range carrying character attributes.
///
/// `range` is in UTF-16 code units, matching `NSTextStorage` indexing. The
/// conversion from Rust byte offsets happens in Rust so no caller here has to
/// think about it.
public struct StyleSpan: Sendable, Equatable {
    public let range: NSRange
    public let kind: SpanKind
    public let depth: UInt16
    /// Heading level, task checked-ness, or a string-table index.
    public let data: UInt32

    public init(range: NSRange, kind: SpanKind, depth: UInt16, data: UInt32) {
        self.range = range
        self.kind = kind
        self.depth = depth
        self.data = data
    }
}

/// A run of literal syntax that live preview collapses.
public struct SyntaxMarker: Sendable, Equatable {
    public let range: NSRange
    /// Index into ``ParsedDocument/blocks``, so the reveal policy can flip
    /// every marker in the caret's block without searching.
    public let block: Int

    public init(range: NSRange, block: Int) {
        self.range = range
        self.block = block
    }
}

/// A block-level range that maps to a layout fragment.
public struct BlockDescriptor: Sendable, Equatable {
    public let range: NSRange
    public let kind: BlockKind
    public let depth: UInt16
    public let data: UInt32
    /// Code-fence language, resolved from the string table at parse time.
    public let info: String?

    public init(range: NSRange, kind: BlockKind, depth: UInt16, data: UInt32, info: String?) {
        self.range = range
        self.kind = kind
        self.depth = depth
        self.data = data
        self.info = info
    }

    /// The alert flavour, for ``BlockKind/callout`` blocks.
    public var calloutKind: CalloutKind? {
        kind == .callout ? CalloutKind(rawValue: data & CalloutKind.mask) : nil
    }

    /// The fold state, for ``BlockKind/callout`` blocks.
    public var calloutFold: CalloutFold? {
        kind == .callout ? CalloutFold(rawValue: data >> CalloutKind.foldShift) ?? .fixed : nil
    }

    /// The heading level 1–6, for ``BlockKind/heading`` blocks.
    public var headingLevel: Int? {
        kind == .heading ? Int(data) : nil
    }

    /// The column this cell occupies, for ``BlockKind/tableCell`` blocks.
    ///
    /// Rows are squared off by the parser — surplus cells dropped, short rows
    /// padded — so this indexes the table's columns directly and never runs
    /// past the header.
    public var tableColumn: Int? {
        kind == .tableCell ? Int(data >> TableAlignment.bits) : nil
    }

    /// How this cell sits in its column, for ``BlockKind/tableCell`` blocks.
    public var tableAlignment: TableAlignment? {
        guard kind == .tableCell else { return nil }
        return TableAlignment(rawValue: data & TableAlignment.mask)
    }

    /// The number of columns, for ``BlockKind/table`` blocks.
    public var tableColumnCount: Int? {
        kind == .table ? Int(data) : nil
    }
}

/// Composable bitflags selecting which non-CommonMark Markdown syntax extensions are active.
///
/// Raw bit positions mirror `SyntaxExtensions` in
/// `core/crates/markdev-md/src/extensions.rs` and `MDSYNTAX_EXT_*` in
/// `core/include/markdev.h` — all eighteen of them, carried as a `UInt32`.
/// The empty set is pure CommonMark: GFM tables, task lists and the rest are
/// flags like any other.
public struct MarkdownSyntaxExtensions: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// `[[wikilink]]`, `[[note|alias]]`, and `![[embed]]` syntax.
    public static let wikilinks = Self(rawValue: 1 << 0)
    /// Obsidian `%%comment%%` spans.
    public static let comments = Self(rawValue: 1 << 1)
    /// Trailing `^block-id` anchors.
    public static let blockIDs = Self(rawValue: 1 << 2)
    /// Inline footnotes written as `^[text]`.
    public static let inlineFootnotes = Self(rawValue: 1 << 3)
    /// Inline `#tag` and `#nested/tag` pills.
    public static let tags = Self(rawValue: 1 << 4)
    /// Inline and cross-run `==highlight==` spans.
    public static let highlights = Self(rawValue: 1 << 5)
    /// Non-standard single-character task statuses such as `- [/]`.
    public static let customTasks = Self(rawValue: 1 << 6)
    /// Obsidian image display size suffixes (`![alt|300](img.png)`).
    public static let imageSizeSyntax = Self(rawValue: 1 << 7)
    /// Extended Obsidian callouts (extra types, custom titles, and `+`/`-` folding).
    public static let obsidianCallouts = Self(rawValue: 1 << 8)
    /// GFM pipe tables.
    public static let tables = Self(rawValue: 1 << 9)
    /// GFM `~strikethrough~` spans.
    public static let strikethrough = Self(rawValue: 1 << 10)
    /// GFM `- [ ]` / `- [x]` task list checkboxes.
    public static let taskLists = Self(rawValue: 1 << 11)
    /// Standard GitHub alerts (`> [!NOTE]`, `> [!TIP]`, …).
    public static let gfmAlerts = Self(rawValue: 1 << 12)
    /// `$…$` / `$$…$$` math and fenced `math` blocks.
    public static let math = Self(rawValue: 1 << 13)
    /// Footnote references and definitions (`[^label]`).
    public static let footnotes = Self(rawValue: 1 << 14)
    /// Definition lists (`term` / `: definition`).
    public static let definitionLists = Self(rawValue: 1 << 15)
    /// Leading YAML (`---`) and TOML (`+++`) frontmatter.
    public static let frontmatter = Self(rawValue: 1 << 16)
    /// Audio, video and PDF image syntax rendered as media embeds.
    public static let mediaEmbeds = Self(rawValue: 1 << 17)
    /// GFM §6.9 extended autolinks for bare `www.`, `http://`, `https://`, and email addresses.
    public static let gfmAutolinks = Self(rawValue: 1 << 18)

    /// Portable GitHub Flavored Markdown — tables, strikethrough, task lists,
    /// GFM alerts, GFM autolinks, footnotes and frontmatter — with no Obsidian,
    /// math, definition-list or media-embed rewrites. `SyntaxExtensions::strict_gfm`.
    public static let strictGFM: Self = [
        .tables,
        .strikethrough,
        .taskLists,
        .gfmAlerts,
        .footnotes,
        .frontmatter,
        .gfmAutolinks,
    ]
    /// Full Obsidian-compatible vault dialect: every extension.
    /// `SyntaxExtensions::obsidian_vault`.
    public static let obsidianVault: Self = [
        .wikilinks,
        .comments,
        .blockIDs,
        .inlineFootnotes,
        .tags,
        .highlights,
        .customTasks,
        .imageSizeSyntax,
        .obsidianCallouts,
        .tables,
        .strikethrough,
        .taskLists,
        .gfmAlerts,
        .math,
        .footnotes,
        .definitionLists,
        .frontmatter,
        .mediaEmbeds,
        .gfmAutolinks,
    ]
}

/// Which local files HTML export or vault detection may inspect.
///
/// Raw values mirror `MDFILE_ACCESS_*` in `core/include/markdev.h`.
public enum MarkdownFileAccess: UInt8, Sendable, Equatable, Hashable {
    case unrestricted = 0
    case vault = 1
    case none = 2
}

/// How Markdown syntax extensions are chosen for parsing, preview, and export.
///
/// Mirrors `DialectPolicy` in `core/crates/markdev-html/src/lib.rs`.
public enum MarkdownDialectPolicy: Sendable, Equatable, Hashable {
    /// Always use the given ``MarkdownSyntaxExtensions`` bitflags.
    case explicit(MarkdownSyntaxExtensions)
    /// Enable ``MarkdownSyntaxExtensions/obsidianVault`` only when `vaultRoot`
    /// directly contains a `.obsidian` directory (bounded, never walking above
    /// `vaultRoot`); otherwise fall back to ``MarkdownSyntaxExtensions/strictGFM``.
    case autoDetectVault

    public static let strictGFM: Self = .explicit(.strictGFM)
    public static let obsidianVault: Self = .explicit(.obsidianVault)

    /// Resolves this policy into concrete extension flags using the shared Rust
    /// bounded `.obsidian` vault detector.
    public func resolve(
        vaultRoot: URL?,
        fileAccess: MarkdownFileAccess = .unrestricted
    ) -> MarkdownSyntaxExtensions {
        switch self {
        case .explicit(let extensions):
            return extensions
        case .autoDetectVault:
            #if canImport(CMarkDev)
                return MarkDevCore.detectObsidianVault(vaultRoot: vaultRoot, fileAccess: fileAccess)
                    ? .obsidianVault : .strictGFM
            #else
                return .strictGFM
            #endif
        }
    }

    var cDialectMode: UInt8 {
        switch self {
        case .explicit: 0
        case .autoDetectVault: 1
        }
    }

    var cExtensions: UInt32 {
        switch self {
        case .explicit(let extensions): extensions.rawValue
        case .autoDetectVault: 0
        }
    }
}

/// The JSON form the core's `*_configured` export functions read as
/// `dialect_policy`: `{"mode": "explicit", "extensions": <bits>}` or
/// `{"mode": "auto_detect_vault"}` — `DialectPolicy` in
/// `core/crates/markdev-html/src/lib.rs`, which refuses unknown bits.
extension MarkdownDialectPolicy: Codable {
    private enum CodingKeys: String, CodingKey {
        case mode, extensions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .mode) {
        case "explicit":
            self = .explicit(
                MarkdownSyntaxExtensions(
                    rawValue: try container.decode(UInt32.self, forKey: .extensions)))
        case "auto_detect_vault":
            self = .autoDetectVault
        case let mode:
            throw DecodingError.dataCorruptedError(
                forKey: .mode, in: container,
                debugDescription: "Unknown dialect mode \(mode).")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .explicit(let extensions):
            try container.encode("explicit", forKey: .mode)
            try container.encode(extensions.rawValue, forKey: .extensions)
        case .autoDetectVault:
            try container.encode("auto_detect_vault", forKey: .mode)
        }
    }
}
