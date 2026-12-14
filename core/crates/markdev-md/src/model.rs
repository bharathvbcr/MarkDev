//! Flat, FFI-friendly model of a parsed Markdown document.
//!
//! The editor never walks a tree. It needs three ordered, flat arrays it can
//! turn into text attributes and layout fragments in a single pass:
//!
//! - [`StyleSpan`] — inline ranges that get character attributes.
//! - [`SyntaxMarker`] — ranges of literal syntax (`**`, `` ` ``, `](url)`)
//!   that live preview collapses when the caret is elsewhere.
//! - [`BlockDescriptor`] — block ranges that map to custom layout fragments.
//!
//! All offsets are **UTF-16 code unit offsets**, not byte offsets, because
//! that is what `NSTextStorage` indexes by. The conversion happens here, in
//! Rust, so Swift never has to think about it. See [`Utf16Mapper`].

use serde::{Deserialize, Serialize};

/// Maximum Markdown source accepted by the parser, in UTF-8 bytes.
pub const MAX_DOCUMENT_BYTES: usize = 16 * 1_048_576;
/// Maximum events consumed from pulldown-cmark for one document.
pub const MAX_PARSE_EVENTS: usize = 2_000_000;
/// Maximum simultaneously-open Markdown constructs.
pub const MAX_PARSE_NESTING: usize = 256;
/// Maximum combined spans, markers, and block descriptors in one result.
pub const MAX_STRUCTURAL_RECORDS: usize = 1_000_000;
/// Maximum number of distinct strings interned in one result.
pub const MAX_INTERNED_STRINGS: usize = 65_536;
/// Maximum UTF-8 length of one interned string.
pub const MAX_INTERNED_STRING_BYTES: usize = 4 * 1024;
/// Maximum combined UTF-8 length of the string table.
pub const MAX_TOTAL_STRING_BYTES: usize = 4 * 1_048_576;
/// Target byte stride between UTF-8/UTF-16 mapping checkpoints.
pub const UTF16_CHECKPOINT_BYTES: usize = 64;

/// Inline construct that carries character attributes.
///
/// Discriminants are part of the FFI contract — append, never renumber.
#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SpanKind {
    Emphasis = 0,
    Strong = 1,
    Strikethrough = 2,
    Superscript = 3,
    Subscript = 4,
    InlineCode = 5,
    Link = 6,
    /// `[[Note]]` or `[[Note|alias]]`.
    WikiLink = 7,
    Image = 8,
    /// `$x$`, `\(...\)`, or the Markdown-escaped `\\(...\\)` form.
    InlineMath = 9,
    /// Heading text itself; `data` carries the level (1–6).
    Heading = 10,
    /// `- [ ]` / `- [x]`; bit 0 of `data` is set when checked. An Obsidian
    /// status such as `[/]` also carries its character above
    /// [`TASK_STATUS_SHIFT`].
    TaskMarker = 11,
    FootnoteReference = 12,
    /// `#tag`, detected by MarkDev rather than pulldown-cmark.
    Tag = 13,
    /// `==highlight==`, detected by MarkDev rather than pulldown-cmark.
    Highlight = 14,
    /// Raw inline HTML.
    InlineHtml = 15,
    /// Obsidian `%%comment%%`, inline or spanning lines. The span covers the
    /// delimiters too; the whole range is also emitted as markers, so it
    /// collapses like an HTML comment whenever its block is not revealed.
    Comment = 16,
    /// Obsidian inline footnote `^[text]`; the span covers `text`.
    InlineFootnote = 17,
}

/// Block construct that maps to a custom `NSTextLayoutFragment`.
///
/// Discriminants are part of the FFI contract — append, never renumber.
#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BlockKind {
    Paragraph = 0,
    /// `data` carries the level (1–6).
    Heading = 1,
    /// Fenced or indented code; `info` indexes the language string table.
    CodeBlock = 2,
    /// A fenced block whose language is `mermaid`, split out so the editor
    /// can route it to the diagram renderer without string comparison.
    MermaidBlock = 3,
    /// `$$…$$`, `\[…\]`, Markdown-escaped `\\[…\\]`, or a fenced `math` block.
    MathBlock = 4,
    Table = 5,
    TableHead = 6,
    TableRow = 7,
    TableCell = 8,
    BlockQuote = 9,
    /// GFM alert (`> [!NOTE]`); `data` carries the [`CalloutKind`].
    Callout = 10,
    /// `data` is 1 for ordered lists.
    List = 11,
    ListItem = 12,
    Rule = 13,
    /// YAML or TOML metadata block at the top of the document.
    Frontmatter = 14,
    FootnoteDefinition = 15,
    HtmlBlock = 16,
    DefinitionList = 17,
    DefinitionListTitle = 18,
    DefinitionListDefinition = 19,
    /// A CommonMark link reference definition (`[label]: dest`).
    ///
    /// pulldown-cmark consumes these internally and emits no event, so they
    /// would otherwise sit in the document as leftover source — visible
    /// syntax with no construct owning them. Detected in a post-pass over
    /// ranges no other block covers.
    LinkReferenceDefinition = 20,
}

/// Callout flavour, carried in the low byte of [`BlockKind::Callout`]'s
/// `data` field (see [`CALLOUT_KIND_MASK`]).
///
/// The first five are GitHub's alerts; the rest are Obsidian's built-in
/// callout types. Aliases (`summary`, `hint`, `faq`, `error`, …) map onto
/// these, and an unknown type renders as [`CalloutKind::Note`], as Obsidian
/// does. Discriminants are part of the FFI contract — append, never renumber.
#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum CalloutKind {
    Note = 0,
    Tip = 1,
    Important = 2,
    Warning = 3,
    Caution = 4,
    /// `abstract`, `summary`, `tldr`.
    Abstract = 5,
    Info = 6,
    Todo = 7,
    /// `success`, `check`, `done`.
    Success = 8,
    /// `question`, `help`, `faq`.
    Question = 9,
    /// `failure`, `fail`, `missing`.
    Failure = 10,
    /// `danger`, `error`.
    Danger = 11,
    Bug = 12,
    Example = 13,
    /// `quote`, `cite`.
    Quote = 14,
}

impl CalloutKind {
    /// The flavour an Obsidian or GitHub callout type name selects.
    ///
    /// Case-insensitive. Unknown names fall back to `Note`, matching
    /// Obsidian, which styles any unrecognised type as a note.
    pub fn from_type_name(name: &str) -> CalloutKind {
        match name.to_ascii_lowercase().as_str() {
            "tip" | "hint" => CalloutKind::Tip,
            "important" => CalloutKind::Important,
            "warning" | "attention" => CalloutKind::Warning,
            "caution" => CalloutKind::Caution,
            "abstract" | "summary" | "tldr" => CalloutKind::Abstract,
            "info" => CalloutKind::Info,
            "todo" => CalloutKind::Todo,
            "success" | "check" | "done" => CalloutKind::Success,
            "question" | "help" | "faq" => CalloutKind::Question,
            "failure" | "fail" | "missing" => CalloutKind::Failure,
            "danger" | "error" => CalloutKind::Danger,
            "bug" => CalloutKind::Bug,
            "example" => CalloutKind::Example,
            "quote" | "cite" => CalloutKind::Quote,
            _ => CalloutKind::Note,
        }
    }

    /// Whether `name` is one of the type names [`Self::from_type_name`]
    /// knows, rather than a custom type that falls back to `Note`.
    pub fn is_known_type_name(name: &str) -> bool {
        name.eq_ignore_ascii_case("note") || Self::from_type_name(name) != CalloutKind::Note
    }
}

/// Shift of a custom task status character within a task marker's `data`.
pub const TASK_STATUS_SHIFT: u32 = 8;

/// Bits of a callout's `data` holding its [`CalloutKind`].
pub const CALLOUT_KIND_MASK: u32 = 0xFF;
/// Shift of the callout's fold state within `data`.
pub const CALLOUT_FOLD_SHIFT: u32 = 8;
/// Fold state: `> [!note]+` — foldable, shown expanded.
pub const CALLOUT_FOLD_EXPANDED: u32 = 1;
/// Fold state: `> [!note]-` — foldable, shown collapsed.
pub const CALLOUT_FOLD_COLLAPSED: u32 = 2;

/// How a table column's cells sit in their column.
///
/// Packed into [`BlockKind::TableCell`]'s `data` alongside the column index —
/// see [`BlockDescriptor::data`]. Two bits, so a column index of any plausible
/// width still fits above it.
#[repr(u32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TableAlignment {
    /// No `:` in the delimiter row. Renders left, but is distinct from an
    /// explicit `:---` so a formatter can round-trip the source unchanged.
    Auto = 0,
    Left = 1,
    Center = 2,
    Right = 3,
}

/// Bits of a `TableCell`'s `data` given over to its alignment.
pub const TABLE_ALIGNMENT_BITS: u32 = 2;
/// Mask selecting the alignment out of a `TableCell`'s `data`.
pub const TABLE_ALIGNMENT_MASK: u32 = (1 << TABLE_ALIGNMENT_BITS) - 1;

/// An inline range carrying character attributes.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct StyleSpan {
    /// UTF-16 offset of the first code unit.
    pub start: u32,
    /// UTF-16 offset one past the last code unit.
    pub end: u32,
    pub kind: u16,
    /// Nesting depth, so the editor can resolve overlapping emphasis.
    pub depth: u16,
    /// Kind-specific payload: heading level, task checked-ness, or an index
    /// into the string table for links and wikilinks.
    pub data: u32,
}

/// A run of literal syntax characters that live preview can collapse.
///
/// Derived structurally rather than by pattern-matching each construct: a
/// marker is any part of a construct's source range not covered by its
/// children. That makes `**`, `` ` ``, `# `, `> `, ` ``` `, `[[`, and
/// `](url)` all fall out of one rule.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyntaxMarker {
    pub start: u32,
    pub end: u32,
    /// Index into the block array, so the reveal policy can flip every
    /// marker in the caret's block without searching.
    pub block: u32,
}

/// A block-level range that maps to a layout fragment.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct BlockDescriptor {
    pub start: u32,
    pub end: u32,
    pub kind: u16,
    pub depth: u16,
    /// Heading level, callout kind, list orderedness, or a table's column
    /// count. For [`BlockKind::TableCell`] it packs two values —
    /// `(column << TABLE_ALIGNMENT_BITS) | alignment` — because a cell needs
    /// both to be laid out and there is only one payload field.
    pub data: u32,
    /// Index into the string table (code fence language), or `u32::MAX`.
    pub info: u32,
}

/// Sentinel for "no string table entry".
pub const NO_INFO: u32 = u32::MAX;

/// The complete parse result handed across the FFI boundary.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParseResult {
    pub spans: Vec<StyleSpan>,
    pub markers: Vec<SyntaxMarker>,
    pub blocks: Vec<BlockDescriptor>,
    /// Deduplicated strings referenced by `data`/`info` indices.
    pub strings: Vec<String>,
    /// **Byte** ranges of top-level (depth 0) blocks, in document order.
    ///
    /// Not exposed over the FFI — this exists for incremental reparsing,
    /// which needs to cut the document at boundaries CommonMark actually
    /// recognises. Blank lines are not sufficient: a loose list contains
    /// them, and cutting there would split one list into two.
    ///
    /// Byte ranges rather than UTF-16 because slicing `&str` is what they
    /// are used for.
    pub top_level: Vec<std::ops::Range<usize>>,
}

/// Owned sparse UTF-8 ↔ UTF-16 checkpoint table.
///
/// Pure-ASCII text needs no table at all (`checkpoints: None`), so conversions
/// are O(1). Non-ASCII text stores one `(byte, utf16)` checkpoint roughly every
/// [`UTF16_CHECKPOINT_BYTES`], bounding each lookup to a binary search plus a
/// short scalar scan.
#[derive(Debug, Clone)]
pub(crate) struct Utf16Checkpoints {
    /// `None` when the source is pure ASCII and offsets map one-to-one.
    checkpoints: Option<Vec<(u32, u32)>>,
    len_utf16: u32,
}

impl Utf16Checkpoints {
    pub(crate) fn new(source: &str) -> Self {
        if source.is_ascii() {
            return Self {
                checkpoints: None,
                len_utf16: source.len() as u32,
            };
        }

        // Sparse character-boundary checkpoints. Mapping scans at most roughly
        // one checkpoint stride from the preceding entry, while even a
        // 16-MiB all-non-ASCII document allocates O(bytes / 64), not one tuple
        // per scalar.
        let capacity = source.len() / UTF16_CHECKPOINT_BYTES + 2;
        let mut checkpoints = Vec::with_capacity(capacity);
        let mut utf16 = 0u32;
        let mut last_checkpoint = 0usize;
        for (byte, ch) in source.char_indices() {
            if byte == 0 || byte.saturating_sub(last_checkpoint) >= UTF16_CHECKPOINT_BYTES {
                checkpoints.push((byte as u32, utf16));
                last_checkpoint = byte;
            }
            utf16 += ch.len_utf16() as u32;
        }
        if checkpoints.last().map(|&(byte, _)| byte as usize) != Some(source.len()) {
            checkpoints.push((source.len() as u32, utf16));
        }

        Self {
            checkpoints: Some(checkpoints),
            len_utf16: utf16,
        }
    }

    /// How many checkpoints the table holds; zero for an ASCII document.
    #[cfg(test)]
    pub(crate) fn checkpoint_count(&self) -> usize {
        self.checkpoints.as_ref().map_or(0, Vec::len)
    }

    pub(crate) fn len_utf16(&self) -> u32 {
        self.len_utf16
    }

    pub(crate) fn to_byte(&self, source: &str, utf16: u32) -> usize {
        let Some(checkpoints) = &self.checkpoints else {
            return (utf16 as usize).min(self.len_utf16 as usize);
        };
        let target = utf16.min(self.len_utf16);
        let index = match checkpoints.binary_search_by_key(&target, |&(_, units)| units) {
            Ok(index) => return checkpoints[index].0 as usize,
            Err(0) => 0,
            Err(index) => index - 1,
        };
        let (start_byte, mut units) = checkpoints[index];
        for (relative, character) in source[start_byte as usize..].char_indices() {
            let byte = start_byte as usize + relative;
            if units >= target {
                return byte;
            }
            let next = units + character.len_utf16() as u32;
            if next > target {
                return byte;
            }
            units = next;
        }
        source.len()
    }

    pub(crate) fn to_utf16(&self, source: &str, byte: usize) -> u32 {
        let Some(checkpoints) = &self.checkpoints else {
            return (byte as u32).min(self.len_utf16);
        };
        let target = byte.min(source.len());
        let index = match checkpoints.binary_search_by_key(&(target as u32), |&(b, _)| b) {
            Ok(index) => return checkpoints[index].1,
            Err(0) => 0,
            Err(index) => index - 1,
        };
        let (start_byte, mut utf16) = checkpoints[index];
        for (relative, character) in source[start_byte as usize..].char_indices() {
            let character_start = start_byte as usize + relative;
            if character_start >= target
                || character_start.saturating_add(character.len_utf8()) > target
            {
                break;
            }
            utf16 += character.len_utf16() as u32;
        }
        utf16.min(self.len_utf16)
    }

    /// Incrementally updates checkpoints after replacing `edit_start..old_edit_end`
    /// with the bytes now residing at `edit_start..new_edit_end` in `new_source`.
    pub(crate) fn apply_edit(
        &mut self,
        new_source: &str,
        edit_start: usize,
        old_edit_end: usize,
        new_edit_end: usize,
        delta_bytes: i64,
        delta_u16: i64,
    ) {
        if edit_start == old_edit_end
            && new_edit_end == edit_start
            && delta_bytes == 0
            && delta_u16 == 0
        {
            return;
        }

        if self.checkpoints.is_none() {
            if new_source[edit_start..new_edit_end].is_ascii() {
                self.len_utf16 = (self.len_utf16 as i64 + delta_u16).max(0) as u32;
                return;
            }
            *self = Self::new(new_source);
            return;
        }

        let Some(cps) = self.checkpoints.as_mut() else {
            return;
        };

        let prefix_len = cps.partition_point(|&(b, _)| (b as usize) < edit_start);
        // Use `<=` so every retained tail checkpoint is strictly after
        // `old_edit_end`, guaranteeing `bridge_end_byte > bridge_start_byte`
        // and no duplicate checkpoints at byte 0 or at edit boundaries.
        let tail_start = cps.partition_point(|&(b, _)| (b as usize) <= old_edit_end);

        // Anchor the bridge scan on the last untouched checkpoint before the edit.
        let (bridge_start_byte, bridge_start_u16, keep_prefix) = if prefix_len > 0 {
            let (b, u) = cps[prefix_len - 1];
            (b as usize, u, prefix_len)
        } else {
            (0usize, 0u32, 0usize)
        };

        let bridge_end_byte = if tail_start < cps.len() {
            (cps[tail_start].0 as i64 + delta_bytes).max(0) as usize
        } else {
            new_source.len()
        };

        let mut bridge: Vec<(u32, u32)> = Vec::new();
        let mut utf16 = bridge_start_u16;
        let mut last_checkpoint = bridge_start_byte;
        if keep_prefix == 0 {
            bridge.push((0, 0));
            last_checkpoint = 0;
        }
        for (relative, ch) in new_source[bridge_start_byte..bridge_end_byte].char_indices() {
            let byte = bridge_start_byte + relative;
            if byte > bridge_start_byte
                && byte.saturating_sub(last_checkpoint) >= UTF16_CHECKPOINT_BYTES
            {
                bridge.push((byte as u32, utf16));
                last_checkpoint = byte;
            }
            utf16 += ch.len_utf16() as u32;
        }

        if tail_start < cps.len() {
            for entry in &mut cps[tail_start..] {
                entry.0 = (entry.0 as i64 + delta_bytes).max(0) as u32;
                entry.1 = (entry.1 as i64 + delta_u16).max(0) as u32;
            }
        } else if bridge.last().map(|&(b, _)| b as usize) != Some(new_source.len())
            && (keep_prefix == 0 || cps[keep_prefix - 1].0 as usize != new_source.len())
        {
            bridge.push((new_source.len() as u32, utf16));
        }

        cps.splice(keep_prefix..tail_start, bridge);
        let count = cps.len();
        self.len_utf16 = (self.len_utf16 as i64 + delta_u16).max(0) as u32;

        // Each edit re-derives checkpoints only between its neighbours, and
        // the last gap it leaves before the retained tail can be short. Those
        // short gaps accumulate across edits, so the table is rebuilt once it
        // holds twice what a fresh one would. A rebuild needs roughly a
        // fresh table's worth of growth since the last one, which keeps its
        // O(n) cost amortised over at least that many edits.
        if count > Self::compaction_threshold(new_source.len()) {
            *self = Self::new(new_source);
        }
    }

    /// Checkpoint count above which [`Utf16Checkpoints::apply_edit`] rebuilds:
    /// twice the most a fresh table of `len` bytes holds.
    fn compaction_threshold(len: usize) -> usize {
        2 * (len / UTF16_CHECKPOINT_BYTES) + 4
    }
}

/// Converts byte offsets into UTF-16 code unit offsets.
///
/// `pulldown-cmark` reports byte offsets into the source `&str`; `NSTextStorage`
/// indexes by UTF-16 code unit. Getting this wrong only shows up once a
/// document contains non-ASCII text, which is exactly when it is most
/// confusing — so the conversion is centralised here and tested directly.
///
/// Pure-ASCII documents (the common case) skip the table entirely, since the
/// two offsets coincide.
pub struct Utf16Mapper<'a> {
    source: &'a str,
    inner: Utf16Checkpoints,
}

impl<'a> Utf16Mapper<'a> {
    pub fn new(source: &'a str) -> Self {
        Self {
            source,
            inner: Utf16Checkpoints::new(source),
        }
    }

    /// Maps a UTF-16 offset back to a byte offset.
    ///
    /// The inverse of [`Utf16Mapper::to_utf16`], for callers that work in
    /// bytes over spans the parser reports in UTF-16. Offsets past the end
    /// clamp, so a stale range can only ever name a smaller slice.
    pub fn to_byte(&self, utf16: u32) -> usize {
        self.inner.to_byte(self.source, utf16)
    }

    /// Total length of the source in UTF-16 code units.
    pub fn len_utf16(&self) -> u32 {
        self.inner.len_utf16()
    }

    /// Maps a byte offset to a UTF-16 offset.
    ///
    /// Byte offsets that fall inside a multi-byte character resolve to the
    /// start of that character, and offsets past the end clamp to the end,
    /// so a bad range can never produce an out-of-bounds text index.
    pub fn to_utf16(&self, byte: usize) -> u32 {
        self.inner.to_utf16(self.source, byte)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ascii_offsets_map_one_to_one() {
        let m = Utf16Mapper::new("hello world");
        assert_eq!(m.to_utf16(0), 0);
        assert_eq!(m.to_utf16(6), 6);
        assert_eq!(m.len_utf16(), 11);
    }

    #[test]
    fn multibyte_characters_shift_utf16_offsets() {
        // "é" is 2 bytes but 1 UTF-16 unit.
        let s = "aébc";
        let m = Utf16Mapper::new(s);
        assert_eq!(m.to_utf16(0), 0); // a
        assert_eq!(m.to_utf16(1), 1); // é starts
        assert_eq!(m.to_utf16(3), 2); // b — byte 3, utf16 2
        assert_eq!(m.to_utf16(4), 3); // c
        assert_eq!(m.len_utf16(), 4);
    }

    #[test]
    fn astral_characters_take_two_utf16_units() {
        // "𝄞" is 4 bytes and 2 UTF-16 units (a surrogate pair).
        let s = "a𝄞b";
        let m = Utf16Mapper::new(s);
        assert_eq!(m.to_utf16(0), 0);
        assert_eq!(m.to_utf16(1), 1); // 𝄞 starts
        assert_eq!(m.to_utf16(5), 3); // b sits after the surrogate pair
        assert_eq!(m.len_utf16(), 4);
    }

    #[test]
    fn offsets_inside_a_character_snap_to_its_start() {
        let m = Utf16Mapper::new("a𝄞b");
        // Bytes 2..4 are interior to the astral character.
        assert_eq!(m.to_utf16(2), 1);
        assert_eq!(m.to_utf16(3), 1);
    }

    #[test]
    fn offsets_past_the_end_clamp() {
        assert_eq!(Utf16Mapper::new("abc").to_utf16(99), 3);
        assert_eq!(Utf16Mapper::new("a𝄞b").to_utf16(99), 4);
    }

    #[test]
    fn reverse_mapping_snaps_surrogate_and_out_of_range_offsets_safely() {
        let source = "a𝄞éz";
        let mapper = Utf16Mapper::new(source);
        assert_eq!(mapper.to_byte(0), 0);
        assert_eq!(mapper.to_byte(1), 1);
        assert_eq!(mapper.to_byte(2), 1, "inside a surrogate pair snaps left");
        assert_eq!(mapper.to_byte(3), 5);
        assert_eq!(mapper.to_byte(4), 7);
        assert_eq!(mapper.to_byte(99), source.len());
    }

    #[test]
    fn non_ascii_mapping_uses_sparse_bounded_checkpoints() {
        let source = "𝄞é".repeat(100_000);
        let mapper = Utf16Mapper::new(&source);
        let checkpoints = mapper.inner.checkpoints.as_ref().expect("non-ASCII table");
        assert!(
            checkpoints.len() <= source.len() / UTF16_CHECKPOINT_BYTES + 2,
            "one checkpoint per scalar would recreate an input-sized allocation"
        );
        for pair in checkpoints.windows(2) {
            let distance = pair[1].0 - pair[0].0;
            assert!(
                distance <= (UTF16_CHECKPOINT_BYTES + 3) as u32,
                "a mapping scan crossed more than one stride: {distance}"
            );
        }
        for byte in [0, 1, 63, 64, 65, source.len() / 2, source.len()] {
            let units = mapper.to_utf16(byte);
            let snapped = mapper.to_byte(units);
            assert!(snapped <= byte.min(source.len()));
            assert!(byte.min(source.len()) - snapped <= 3);
        }
    }

    fn assert_checkpoints_match_fresh(cps: &Utf16Checkpoints, text: &str) {
        let fresh = Utf16Mapper::new(text);
        assert_eq!(cps.len_utf16(), fresh.len_utf16(), "len_utf16 mismatch");
        if let Some(table) = &cps.checkpoints {
            assert!(!table.is_empty(), "checkpoint table must never be empty");
            assert_eq!(table[0], (0, 0), "first checkpoint must be (0, 0)");
            for pair in table.windows(2) {
                assert!(
                    pair[0].0 < pair[1].0 && pair[0].1 < pair[1].1,
                    "checkpoints must be strictly increasing: {:?} vs {:?}",
                    pair[0],
                    pair[1]
                );
            }
            for &(byte, _) in table {
                assert!(
                    text.is_char_boundary(byte as usize),
                    "checkpoint byte {byte} is not a char boundary"
                );
            }
        }
        for byte in 0..=text.len() + 2 {
            assert_eq!(
                cps.to_utf16(text, byte),
                fresh.to_utf16(byte),
                "to_utf16({byte}) mismatch"
            );
        }
        for u16_off in 0..=fresh.len_utf16() + 2 {
            assert_eq!(
                cps.to_byte(text, u16_off),
                fresh.to_byte(u16_off),
                "to_byte({u16_off}) mismatch"
            );
        }
    }

    fn edit_and_check(
        text: &mut String,
        cps: &mut Utf16Checkpoints,
        range: std::ops::Range<usize>,
        replacement: &str,
    ) {
        let removed_u16 = cps.to_utf16(text, range.end) - cps.to_utf16(text, range.start);
        let added_u16 = replacement.encode_utf16().count() as u32;
        let delta_bytes = replacement.len() as i64 - (range.end - range.start) as i64;
        let delta_u16 = added_u16 as i64 - removed_u16 as i64;
        let new_end = range.start + replacement.len();
        text.replace_range(range.clone(), replacement);
        cps.apply_edit(
            text,
            range.start,
            range.end,
            new_end,
            delta_bytes,
            delta_u16,
        );
        assert_checkpoints_match_fresh(cps, text);
    }

    #[test]
    fn incremental_checkpoint_edits_match_fresh_mapper_across_edge_cases() {
        // Start pure ASCII, then introduce non-ASCII, then exercise boundary edits.
        let mut text = "a".repeat(200);
        let mut cps = Utf16Checkpoints::new(&text);
        assert_checkpoints_match_fresh(&cps, &text);

        // Pure ASCII edit stays checkpoint-free.
        edit_and_check(&mut text, &mut cps, 10..20, "bcdef");
        assert!(cps.checkpoints.is_none());

        // Inserting surrogate pair transitions to checkpointed table.
        edit_and_check(&mut text, &mut cps, 5..5, "𝄞café🎉");
        assert!(cps.checkpoints.is_some());

        // No-op edit at byte 0 must not duplicate (0, 0).
        edit_and_check(&mut text, &mut cps, 0..0, "");

        // Insert at byte 0.
        edit_and_check(&mut text, &mut cps, 0..0, "日本語");

        // Delete across the first checkpoint boundary from byte 0.
        let cp1 = cps.checkpoints.as_ref().unwrap()[1].0 as usize;
        edit_and_check(&mut text, &mut cps, 0..cp1, "");

        // Insert a large multi-checkpoint non-ASCII span in the middle.
        let mid = text.char_indices().nth(text.chars().count() / 2).unwrap().0;
        edit_and_check(&mut text, &mut cps, mid..mid, &"𝄞é日".repeat(30));

        // Delete to empty document.
        let len = text.len();
        edit_and_check(&mut text, &mut cps, 0..len, "");

        // Re-populate from empty.
        edit_and_check(&mut text, &mut cps, 0..0, "hello 𝄞 world");
    }

    #[test]
    fn randomized_checkpoint_edits_match_fresh_and_stay_bounded() {
        // Deterministic LCG, so a failure reproduces without a seed file.
        let mut state = 0x9E37_79B9_7F4A_7C15u64;
        let mut next = |bound: usize| {
            state = state
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            ((state >> 33) as usize) % bound.max(1)
        };
        let alphabet = ["a", "é", "日", "𝄞", "🎉", " ", "\n", "z"];
        let mut text = "é𝄞 mixed start ".repeat(20);
        let mut cps = Utf16Checkpoints::new(&text);
        for _ in 0..400 {
            let snap = |t: &str, b: usize| {
                (0..=b.min(t.len()))
                    .rev()
                    .find(|&i| t.is_char_boundary(i))
                    .unwrap()
            };
            let (start, end) = match next(4) {
                // At the head of the document.
                0 => (0, snap(&text, next(80))),
                // At its end.
                1 => (text.len(), text.len()),
                // Anywhere, spanning up to a few checkpoint strides.
                _ => {
                    let start = snap(&text, next(text.len() + 1));
                    (start, snap(&text, start + next(200)))
                }
            };
            let replacement: String = (0..next(90))
                .map(|_| alphabet[next(alphabet.len())])
                .collect();
            edit_and_check(&mut text, &mut cps, start..end, &replacement);
            if let Some(table) = &cps.checkpoints {
                assert!(table.len() <= Utf16Checkpoints::compaction_threshold(text.len()));
                for pair in table.windows(2) {
                    assert!(
                        pair[1].0 - pair[0].0 <= (UTF16_CHECKPOINT_BYTES + 3) as u32,
                        "a lookup would scan more than one stride"
                    );
                }
            }
        }
    }
}
