//! Incremental reparsing.
//!
//! # Three-tier strategy
//!
//! 1. **Shift-only fast path ([`Reparse::Shifted`])** — applies when an edit
//!    is inert, clear of line prefixes, and strictly inside a plain-prose
//!    top-level block with no adjacent spans or markers. Uses cached UTF-16
//!    checkpoints ([`Utf16Checkpoints`]) and binary search over `top_level`,
//!    `markers`, and `spans` to avoid O(N) prefix scans and linear lookups.
//! 2. **Scoped partial reparse ([`Reparse::Scoped`])** — applies to two
//!    strictly bounded edit classes where isolation invariants can be verified
//!    before and after parsing the slice:
//!    - A single-line edit inside a GFM table body row (preserving newlines
//!      and leaving header/delimiter untouched): reparses only header +
//!      delimiter + edited row, splices `TableRow` / `TableCell` blocks,
//!      spans, and markers, and shifts tail offsets.
//!    - An edit strictly inside a standalone top-level paragraph separated by
//!      blank lines and free of fence openings, list continuations, footnote
//!      definitions, or link reference definitions: reparses that single
//!      paragraph slice, verifies it remains a single `Paragraph`, splices
//!      `spans` and `markers`, and shifts tail offsets.
//! 3. **Full reparse ([`Reparse::Full`])** — fallback whenever any boundary,
//!    structural, or string-table invariant is uncertain.
//!
//! # Guardrails against historical block-splicing failure modes
//!
//! Earlier naive block-splicing prototypes broke in four ways caught by
//! property tests:
//!
//! 1. An edit that opens a code fence swallows the rest of the file.
//! 2. ```` ```# Heading ```` is an *opening* fence with an info string, not a
//!    closing one.
//! 3. A list continues lazily into the paragraph below it, growing past the
//!    boundary the slice was cut on.
//! 4. Nested blocks (such as list items) reparse differently in isolation.
//!
//! Both scoped paths refuse any edit touching code fences, indentation, block
//! prefixes, document-wide references, or multi-block delimiters, and
//! re-verify the reparsed slice's block structure before splicing.

use std::ops::Range;

use super::extensions::SyntaxExtensions;
use super::model::{
    BlockDescriptor, BlockKind, ParseResult, SpanKind, StyleSpan, SyntaxMarker, Utf16Checkpoints,
    MAX_DOCUMENT_BYTES, MAX_INTERNED_STRINGS, MAX_STRUCTURAL_RECORDS, MAX_TOTAL_STRING_BYTES,
    NO_INFO,
};
use super::parse::{parse_checked_with_extensions, ParseError};

/// What a [`Document::replace`] actually did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reparse {
    /// The edit was invalid or would exceed a parser/resource bound. The text
    /// and the previous parse are unchanged.
    Rejected,
    /// The whole document was reparsed.
    Full,
    /// No reparse was needed; offsets were shifted. Carries the byte range of
    /// the edit, so the caller knows what to restyle.
    Shifted(Range<usize>),
    /// A single bounded block or table row was reparsed and spliced into the
    /// existing parse model. Carries the byte range of the edit.
    Scoped(Range<usize>),
}

/// A Markdown document that avoids reparsing when it provably can.
#[derive(Debug, Clone)]
pub struct Document {
    text: String,
    result: ParseResult,
    extensions: SyntaxExtensions,
    utf16: Utf16Checkpoints,
    max_span_len: u32,
    max_marker_len: u32,
    max_block_len: u32,
    blocks_sorted_by_start: bool,
    has_link_ref_defs: bool,
    has_comment_delimiters: bool,
}

enum StringPlan {
    NoChange,
    RemapOnly(Vec<u32>),
    InsertAt { pos: usize, strings: Vec<String> },
}

impl Document {
    fn from_parts(text: String, result: ParseResult, extensions: SyntaxExtensions) -> Self {
        let utf16 = Utf16Checkpoints::new(&text);
        let has_comment_delimiters =
            extensions.contains(SyntaxExtensions::COMMENTS) && text.contains("%%");
        let mut doc = Self {
            text,
            result,
            extensions,
            utf16,
            max_span_len: 0,
            max_marker_len: 0,
            max_block_len: 0,
            blocks_sorted_by_start: true,
            has_link_ref_defs: false,
            has_comment_delimiters,
        };
        doc.recompute_metadata();
        doc
    }

    fn recompute_metadata(&mut self) {
        self.max_span_len = self
            .result
            .spans
            .iter()
            .map(|s| s.end.saturating_sub(s.start))
            .max()
            .unwrap_or(0);
        self.max_marker_len = self
            .result
            .markers
            .iter()
            .map(|m| m.end.saturating_sub(m.start))
            .max()
            .unwrap_or(0);
        let mut max_block_len = 0u32;
        let mut sorted = true;
        let mut prev_start = 0u32;
        let mut has_link_ref_defs = false;
        for (i, b) in self.result.blocks.iter().enumerate() {
            max_block_len = max_block_len.max(b.end.saturating_sub(b.start));
            if i > 0 && b.start < prev_start {
                sorted = false;
            }
            prev_start = b.start;
            if b.kind == BlockKind::LinkReferenceDefinition as u16 {
                has_link_ref_defs = true;
            }
        }
        self.max_block_len = max_block_len;
        self.blocks_sorted_by_start = sorted;
        self.has_link_ref_defs = has_link_ref_defs;
    }

    /// Creates a known-bounded document, parsing it in full with the default
    /// [`SyntaxExtensions::obsidian_vault`] dialect.
    ///
    /// Untrusted input must use [`Document::try_from_str`]. This compatibility
    /// entry point panics on rejection rather than manufacturing an empty
    /// document that callers could mistake for a successful parse.
    pub fn new(text: impl Into<String>) -> Self {
        Self::new_with_extensions(text, SyntaxExtensions::obsidian_vault())
    }

    /// Creates a known-bounded document parsed with custom [`SyntaxExtensions`].
    pub fn new_with_extensions(text: impl Into<String>, extensions: SyntaxExtensions) -> Self {
        let text = text.into();
        let result = parse_checked_with_extensions(&text, extensions)
            .expect("Markdown source exceeds the parser contract");
        Self::from_parts(text, result, extensions)
    }

    /// Creates a document from untrusted text without allocating its owned
    /// copy until the parser has accepted the complete input.
    pub fn try_from_str(text: &str) -> Result<Self, ParseError> {
        Self::try_from_str_with_extensions(text, SyntaxExtensions::obsidian_vault())
    }

    /// Creates a document from untrusted text using custom [`SyntaxExtensions`].
    pub fn try_from_str_with_extensions(
        text: &str,
        extensions: SyntaxExtensions,
    ) -> Result<Self, ParseError> {
        let result = parse_checked_with_extensions(text, extensions)?;
        Ok(Self::from_parts(text.to_owned(), result, extensions))
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn result(&self) -> &ParseResult {
        &self.result
    }

    /// The syntax extension flags used to parse and incrementally reparse this document.
    pub fn extensions(&self) -> SyntaxExtensions {
        self.extensions
    }

    /// UTF-16 length of the text, so a caller mirroring this document (an
    /// `NSTextStorage`, say) can detect that the two have drifted apart and
    /// resynchronise rather than apply edits at wrong offsets.
    pub fn len_utf16(&self) -> u32 {
        self.utf16.len_utf16()
    }

    /// Converts a UTF-16 offset into a byte offset.
    ///
    /// Callers on the Swift side think in UTF-16 because `NSTextStorage`
    /// does; this crate slices `&str`, which is bytes. Offsets past the end
    /// clamp, so a stale offset truncates rather than panicking.
    pub fn byte_offset(&self, utf16: u32) -> usize {
        self.utf16.to_byte(&self.text, utf16)
    }

    /// Replaces the bytes in `range` with `replacement`.
    ///
    /// Takes the shift-only fast path when the edit cannot change structure,
    /// the scoped partial-reparse path for bounded table-row or isolated
    /// paragraph edits, and falls back to a full reparse otherwise.
    pub fn replace(&mut self, range: Range<usize>, replacement: &str) -> Reparse {
        let valid = range.start <= range.end
            && range.end <= self.text.len()
            && self.text.is_char_boundary(range.start)
            && self.text.is_char_boundary(range.end);
        if !valid {
            // Refuse to corrupt the buffer: leave it untouched rather than
            // silently mangling it.
            return Reparse::Rejected;
        }

        let removed_bytes = range.end - range.start;
        let Some(new_byte_count) = self
            .text
            .len()
            .checked_sub(removed_bytes)
            .and_then(|count| count.checked_add(replacement.len()))
        else {
            return Reparse::Rejected;
        };
        if new_byte_count > MAX_DOCUMENT_BYTES || replacement.as_bytes().contains(&0) {
            return Reparse::Rejected;
        }

        // Capture UTF-16 offsets once against the old text using cached
        // checkpoints instead of scanning from byte 0 repeatedly.
        let edit_start_u16 = self.utf16.to_utf16(self.text.as_str(), range.start);
        let edit_end_u16 = if range.start == range.end {
            edit_start_u16
        } else {
            self.utf16.to_utf16(self.text.as_str(), range.end)
        };
        let removed_u16 = edit_end_u16.saturating_sub(edit_start_u16);

        if self.is_shiftable(&range, replacement, edit_start_u16, edit_end_u16) {
            let added_u16 = count_utf16(replacement);
            let delta_u16 = added_u16 as i64 - removed_u16 as i64;
            let delta_bytes = replacement.len() as i64 - removed_bytes as i64;
            let new_end = range.start + replacement.len();

            self.text.replace_range(range.clone(), replacement);
            self.utf16.apply_edit(
                &self.text,
                range.start,
                range.end,
                new_end,
                delta_bytes,
                delta_u16,
            );
            if delta_u16 != 0 || delta_bytes != 0 {
                self.shift(
                    edit_start_u16,
                    removed_u16,
                    delta_u16,
                    range.start,
                    delta_bytes,
                );
            }
            return Reparse::Shifted(range.start..new_end);
        }

        if let Some(scoped) = self.try_scoped_reparse(&range, replacement, removed_u16) {
            return scoped;
        }

        // Parse a prospective copy first. Any event, nesting, record, or
        // string-table rejection leaves both the old text and old model
        // intact instead of committing text with a stale parse.
        let mut candidate = self.text.clone();
        candidate.replace_range(range, replacement);
        let Ok(parsed) = parse_checked_with_extensions(&candidate, self.extensions) else {
            return Reparse::Rejected;
        };
        self.text = candidate;
        self.result = parsed;
        self.utf16 = Utf16Checkpoints::new(&self.text);
        self.has_comment_delimiters =
            self.extensions.contains(SyntaxExtensions::COMMENTS) && self.text.contains("%%");
        self.recompute_metadata();
        Reparse::Full
    }

    /// Whether the edit can be applied by shifting offsets alone.
    fn is_shiftable(
        &self,
        edit: &Range<usize>,
        replacement: &str,
        start_u16: u32,
        end_u16: u32,
    ) -> bool {
        if self.result.top_level.is_empty() {
            return false;
        }
        let Some(removed) = self.text.get(edit.clone()) else {
            return false;
        };
        if !is_inert(replacement) || !is_inert(removed) {
            return false;
        }
        if creates_trailing_whitespace(&self.text, edit, replacement) {
            return false;
        }
        if !clear_of_line_start(&self.text, edit.start) {
            return false;
        }

        // The edit must sit strictly inside one plain-prose top-level block.
        let tl_idx = self
            .result
            .top_level
            .partition_point(|range| range.end <= edit.start);
        let Some(block) = self.result.top_level.get(tl_idx) else {
            return false;
        };
        if !(block.start < edit.start && block.end > edit.end) {
            return false;
        }
        let Some(text) = self.text.get(block.clone()) else {
            return false;
        };
        if !is_plain_prose(text) {
            return false;
        }

        // The edit must not touch a marker or span, even at its edge.
        //
        // A block's trailing whitespace is itself a marker — the gap between
        // the last text child and the block's end. Typing a space next to it
        // *extends* that marker, so the parse genuinely changes and shifting
        // would be wrong. Requiring a one-unit gap on each side rules that
        // out without needing to reason about which markers are adjacent.
        let low = start_u16.saturating_sub(1);
        let high = end_u16.saturating_add(1);

        if any_marker_touches(&self.result.markers, self.max_marker_len, low, high) {
            return false;
        }
        if any_span_touches(&self.result.spans, self.max_span_len, low, high) {
            return false;
        }
        true
    }

    /// Shifts every recorded offset past the edit.
    ///
    /// Ranges are one of three kinds: entirely before the edit (untouched),
    /// entirely after it (moved by the delta), or containing it (only the end
    /// moves). Nothing can partially overlap, because a plain-prose block has
    /// no spans or markers inside it to cut across.
    fn shift(
        &mut self,
        edit_u16: u32,
        removed_u16: u32,
        delta_u16: i64,
        edit_byte: usize,
        delta_bytes: i64,
    ) {
        let removed_end = edit_u16 + removed_u16;

        let shift_pair = |start: &mut u32, end: &mut u32| {
            if *end <= edit_u16 {
                return;
            }
            if *start >= removed_end {
                *start = shift_u32(*start, delta_u16);
                *end = shift_u32(*end, delta_u16);
            } else {
                *end = shift_u32(*end, delta_u16);
            }
        };

        let block_start_idx = if self.blocks_sorted_by_start {
            let min_start = edit_u16.saturating_sub(self.max_block_len);
            self.result.blocks.partition_point(|b| b.start <= min_start)
        } else {
            0
        };
        for block in &mut self.result.blocks[block_start_idx..] {
            shift_pair(&mut block.start, &mut block.end);
            let len = block.end.saturating_sub(block.start);
            if len > self.max_block_len {
                self.max_block_len = len;
            }
        }

        let span_min_start = edit_u16.saturating_sub(self.max_span_len);
        let span_start_idx = self
            .result
            .spans
            .partition_point(|s| s.start <= span_min_start);
        for span in &mut self.result.spans[span_start_idx..] {
            shift_pair(&mut span.start, &mut span.end);
        }

        let marker_min_start = edit_u16.saturating_sub(self.max_marker_len);
        let marker_start_idx = self
            .result
            .markers
            .partition_point(|m| m.start <= marker_min_start);
        for marker in &mut self.result.markers[marker_start_idx..] {
            shift_pair(&mut marker.start, &mut marker.end);
        }

        let tl_start_idx = self
            .result
            .top_level
            .partition_point(|r| r.end <= edit_byte);
        for range in &mut self.result.top_level[tl_start_idx..] {
            if range.end <= edit_byte {
                continue;
            }
            if range.start >= edit_byte {
                range.start = shift_usize(range.start, delta_bytes);
            }
            range.end = shift_usize(range.end, delta_bytes);
        }
    }

    /// Attempts the scoped partial-reparse tier before falling back to a full
    /// document reparse.
    fn try_scoped_reparse(
        &mut self,
        range: &Range<usize>,
        replacement: &str,
        removed_u16: u32,
    ) -> Option<Reparse> {
        if self.has_comment_delimiters || self.result.top_level.is_empty() {
            return None;
        }
        if self.extensions.contains(SyntaxExtensions::COMMENTS) && replacement.contains("%%") {
            return None;
        }

        let tl_idx = self
            .result
            .top_level
            .partition_point(|r| r.end <= range.start);
        let tl = self.result.top_level.get(tl_idx)?.clone();
        if range.start < tl.start || range.end > tl.end {
            return None;
        }

        let tl_start_u16 = self.utf16.to_utf16(&self.text, tl.start);
        let tl_end_u16 = self.utf16.to_utf16(&self.text, tl.end);
        let top_block_idx = self.find_top_level_block(tl_start_u16, tl_end_u16)?;
        let top_kind = self.result.blocks[top_block_idx].kind;

        if top_kind == BlockKind::Table as u16 {
            return self.try_scoped_table_row(
                range,
                replacement,
                removed_u16,
                tl_idx,
                tl,
                top_block_idx,
            );
        }
        if top_kind == BlockKind::Paragraph as u16 {
            return self.try_scoped_paragraph(
                range,
                replacement,
                removed_u16,
                tl_idx,
                tl,
                tl_start_u16,
                tl_end_u16,
                top_block_idx,
            );
        }
        None
    }

    fn find_top_level_block(&self, start_u16: u32, end_u16: u32) -> Option<usize> {
        if self.blocks_sorted_by_start {
            let idx = self.result.blocks.partition_point(|b| b.start < start_u16);
            for (offset, b) in self.result.blocks[idx..].iter().enumerate() {
                if b.start > start_u16 {
                    break;
                }
                if b.depth == 0 && b.start == start_u16 && b.end == end_u16 {
                    return Some(idx + offset);
                }
            }
            None
        } else {
            self.result
                .blocks
                .iter()
                .position(|b| b.depth == 0 && b.start == start_u16 && b.end == end_u16)
        }
    }

    /// Scoped partial reparse for a single-line edit inside a GFM table body
    /// row that preserves newlines and leaves the header and delimiter rows
    /// untouched.
    fn try_scoped_table_row(
        &mut self,
        range: &Range<usize>,
        replacement: &str,
        removed_u16: u32,
        tl_idx: usize,
        tl: Range<usize>,
        table_block_idx: usize,
    ) -> Option<Reparse> {
        let removed = self.text.get(range.clone())?;
        if removed.contains('\n')
            || removed.contains('\r')
            || replacement.contains('\n')
            || replacement.contains('\r')
        {
            return None;
        }

        let table_text = self.text.get(tl.clone())?;
        if table_text.contains('\r') {
            return None;
        }

        let nl0 = table_text.find('\n')?;
        let header_line = &table_text[..nl0];
        let after_nl0 = nl0 + 1;
        let nl1_rel = table_text[after_nl0..].find('\n')?;
        let delim_line = &table_text[after_nl0..after_nl0 + nl1_rel];
        let body_start = tl.start + after_nl0 + nl1_rel + 1;

        // Edit must sit inside a body row, strictly after the delimiter row.
        if range.start < body_start || body_start >= tl.end {
            return None;
        }

        let row_start = self.text[body_start..range.start]
            .rfind('\n')
            .map_or(body_start, |i| body_start + i + 1);
        let row_nl = self.text[range.end..tl.end]
            .find('\n')
            .map(|i| range.end + i);
        let has_trailing_nl = row_nl.is_some();
        let row_line_end = row_nl.unwrap_or(tl.end);
        let row_end = row_nl.map_or(tl.end, |i| i + 1);
        if range.end > row_line_end {
            return None;
        }

        let old_row = &self.text[row_start..row_end];
        if has_scoped_hazard_tokens(old_row) || has_scoped_hazard_tokens(replacement) {
            return None;
        }
        if self.has_link_ref_defs && (old_row.contains('[') || replacement.contains('[')) {
            return None;
        }

        let row_start_u16 = self.utf16.to_utf16(&self.text, row_start);
        let row_end_u16 = self.utf16.to_utf16(&self.text, row_end);
        let row_line_end_u16 = if has_trailing_nl {
            row_end_u16.saturating_sub(1)
        } else {
            row_end_u16
        };

        // Locate the existing TableRow block and its TableCell children.
        let old_row_block_idx =
            self.find_table_row_block(table_block_idx, row_start_u16, row_end_u16)?;
        let old_row_block = self.result.blocks[old_row_block_idx];
        let row_block_includes_nl = old_row_block.end == row_end_u16;
        if !row_block_includes_nl && old_row_block.end != row_line_end_u16 {
            return None;
        }

        let mut old_row_blocks_end = old_row_block_idx + 1;
        while old_row_blocks_end < self.result.blocks.len() {
            let b = self.result.blocks[old_row_blocks_end];
            if b.depth == 2 && b.kind == BlockKind::TableCell as u16 && b.end <= row_end_u16 {
                // Short ragged rows get synthetic zero-length padding cells
                // whose emission order in pulldown-cmark depends on whether a
                // following row exists; fall back to Full for those rows.
                if b.start == b.end {
                    return None;
                }
                old_row_blocks_end += 1;
            } else {
                break;
            }
        }
        // Also check whether the next row begins with a synthetic zero-length
        // padding cell leaked from this short ragged row.
        if self
            .result
            .blocks
            .get(old_row_blocks_end + 1)
            .is_some_and(|b| {
                b.kind == BlockKind::TableCell as u16 && b.start == b.end && b.start == row_end_u16
            })
        {
            return None;
        }

        // Build mini-table: header + delimiter + edited row.
        let new_row_line_len =
            (range.start - row_start) + replacement.len() + (row_line_end - range.end);
        let mini_row_offset_bytes = header_line.len() + 1 + delim_line.len() + 1;
        let mut mini = String::with_capacity(
            mini_row_offset_bytes + new_row_line_len + usize::from(has_trailing_nl),
        );
        mini.push_str(header_line);
        mini.push('\n');
        mini.push_str(delim_line);
        mini.push('\n');
        mini.push_str(&self.text[row_start..range.start]);
        mini.push_str(replacement);
        mini.push_str(&self.text[range.end..row_line_end]);
        if has_trailing_nl {
            mini.push('\n');
        }

        let mini_parsed = parse_checked_with_extensions(&mini, self.extensions).ok()?;
        if mini_parsed.top_level.len() != 1 || mini_parsed.top_level[0] != (0..mini.len()) {
            return None;
        }
        let mini_table = mini_parsed.blocks.first()?;
        if mini_table.kind != BlockKind::Table as u16
            || mini_table.depth != 0
            || mini_table.data != self.result.blocks[table_block_idx].data
        {
            return None;
        }

        let mini_row_offset_u16 = count_utf16(&mini[..mini_row_offset_bytes]);
        let mini_len_u16 = count_utf16(&mini);
        let expected_mini_row_end_u16 = if row_block_includes_nl {
            mini_len_u16
        } else {
            mini_len_u16.saturating_sub(u32::from(has_trailing_nl))
        };

        let mini_row_idx = mini_parsed
            .blocks
            .iter()
            .position(|b| b.kind == BlockKind::TableRow as u16 && b.depth == 1)?;
        let mini_row = mini_parsed.blocks[mini_row_idx];
        if mini_row.start != mini_row_offset_u16 || mini_row.end != expected_mini_row_end_u16 {
            return None;
        }
        // Every block after mini_row_idx must be a non-empty depth-2 TableCell of this row.
        for b in &mini_parsed.blocks[mini_row_idx + 1..] {
            if b.kind != BlockKind::TableCell as u16 || b.depth != 2 || b.start == b.end {
                return None;
            }
        }

        let old_span_range = find_contained_span_range(
            &self.result.spans,
            self.max_span_len,
            row_start_u16,
            row_end_u16,
        )?;
        let old_marker_range = find_contained_marker_range(
            &self.result.markers,
            self.max_marker_len,
            row_start_u16,
            row_end_u16,
        )?;

        // Collect new spans and markers belonging strictly to the edited row.
        let mini_row_spans: Vec<StyleSpan> = mini_parsed
            .spans
            .iter()
            .copied()
            .filter(|s| s.start >= mini_row_offset_u16)
            .collect();
        let mini_row_markers: Vec<SyntaxMarker> = mini_parsed
            .markers
            .iter()
            .copied()
            .filter(|m| m.start >= mini_row_offset_u16)
            .collect();
        // Ensure no span or marker from the header crosses into the row.
        if mini_parsed
            .spans
            .iter()
            .any(|s| s.start < mini_row_offset_u16 && s.end > mini_row_offset_u16)
            || mini_parsed
                .markers
                .iter()
                .any(|m| m.start < mini_row_offset_u16 && m.end > mini_row_offset_u16)
        {
            return None;
        }

        let (row_strings, span_local_string_idx) =
            extract_slice_strings(&mini_row_spans, &mini_parsed.strings)?;
        let string_plan = self.plan_string_reconciliation(
            &self.result.spans[old_span_range.clone()],
            row_start_u16..row_end_u16,
            &row_strings,
        )?;

        let new_row_blocks_slice = &mini_parsed.blocks[mini_row_idx..];
        let old_row_block_count = old_row_blocks_end - old_row_block_idx;
        let new_row_block_count = new_row_blocks_slice.len();
        let total_records = self
            .result
            .blocks
            .len()
            .checked_sub(old_row_block_count)?
            .checked_add(new_row_block_count)?
            .checked_add(
                self.result
                    .spans
                    .len()
                    .checked_sub(old_span_range.len())?
                    .checked_add(mini_row_spans.len())?,
            )?
            .checked_add(
                self.result
                    .markers
                    .len()
                    .checked_sub(old_marker_range.len())?
                    .checked_add(mini_row_markers.len())?,
            )?;
        if total_records > MAX_STRUCTURAL_RECORDS {
            return None;
        }

        // All invariants verified — commit the scoped table-row splice.
        let added_u16 = count_utf16(replacement);
        let delta_u16 = added_u16 as i64 - removed_u16 as i64;
        let delta_bytes = replacement.len() as i64 - removed.len() as i64;
        let new_end = range.start + replacement.len();
        let coord_shift = row_start_u16 as i64 - mini_row_offset_u16 as i64;

        let string_map = self.apply_string_plan(string_plan);

        self.text.replace_range(range.clone(), replacement);
        self.utf16.apply_edit(
            &self.text,
            range.start,
            range.end,
            new_end,
            delta_bytes,
            delta_u16,
        );

        // Shift offsets strictly after the edited row (and update enclosing table/top_level end).
        if delta_u16 != 0 {
            self.result.blocks[table_block_idx].end =
                shift_u32(self.result.blocks[table_block_idx].end, delta_u16);
            self.max_block_len = self.max_block_len.max(
                self.result.blocks[table_block_idx]
                    .end
                    .saturating_sub(self.result.blocks[table_block_idx].start),
            );
            for b in &mut self.result.blocks[old_row_blocks_end..] {
                if b.start >= row_end_u16 {
                    b.start = shift_u32(b.start, delta_u16);
                    b.end = shift_u32(b.end, delta_u16);
                } else if b.end >= row_end_u16 {
                    b.end = shift_u32(b.end, delta_u16);
                }
            }
            for s in &mut self.result.spans[old_span_range.end..] {
                s.start = shift_u32(s.start, delta_u16);
                s.end = shift_u32(s.end, delta_u16);
            }
            for m in &mut self.result.markers[old_marker_range.end..] {
                m.start = shift_u32(m.start, delta_u16);
                m.end = shift_u32(m.end, delta_u16);
            }
        }
        if delta_bytes != 0 {
            self.result.top_level[tl_idx].end =
                shift_usize(self.result.top_level[tl_idx].end, delta_bytes);
            for r in &mut self.result.top_level[tl_idx + 1..] {
                r.start = shift_usize(r.start, delta_bytes);
                r.end = shift_usize(r.end, delta_bytes);
            }
        }

        let delta_blocks = new_row_block_count as isize - old_row_block_count as isize;
        let translated_blocks: Vec<BlockDescriptor> = new_row_blocks_slice
            .iter()
            .map(|b| BlockDescriptor {
                start: shift_u32(b.start, coord_shift),
                end: shift_u32(b.end, coord_shift),
                kind: b.kind,
                depth: b.depth,
                data: b.data,
                info: b.info,
            })
            .collect();
        for b in &translated_blocks {
            self.max_block_len = self.max_block_len.max(b.end.saturating_sub(b.start));
        }
        self.result
            .blocks
            .splice(old_row_block_idx..old_row_blocks_end, translated_blocks);

        if delta_blocks != 0 {
            let threshold = old_row_blocks_end as u32;
            for m in &mut self.result.markers {
                if m.block >= threshold {
                    m.block = (m.block as isize + delta_blocks) as u32;
                }
            }
        }

        let translated_spans: Vec<StyleSpan> = mini_row_spans
            .into_iter()
            .zip(span_local_string_idx)
            .map(|(mut s, local_str)| {
                s.start = shift_u32(s.start, coord_shift);
                s.end = shift_u32(s.end, coord_shift);
                if let Some(local_idx) = local_str {
                    s.data = string_map[local_idx];
                }
                self.max_span_len = self.max_span_len.max(s.end.saturating_sub(s.start));
                s
            })
            .collect();
        self.result.spans.splice(old_span_range, translated_spans);

        let translated_markers: Vec<SyntaxMarker> = mini_row_markers
            .into_iter()
            .map(|mut m| {
                m.start = shift_u32(m.start, coord_shift);
                m.end = shift_u32(m.end, coord_shift);
                m.block = if m.block == 0 {
                    table_block_idx as u32
                } else {
                    (old_row_block_idx + (m.block as usize - mini_row_idx)) as u32
                };
                self.max_marker_len = self.max_marker_len.max(m.end.saturating_sub(m.start));
                m
            })
            .collect();
        self.result
            .markers
            .splice(old_marker_range, translated_markers);

        Some(Reparse::Scoped(range.start..new_end))
    }

    fn find_table_row_block(
        &self,
        table_block_idx: usize,
        row_start_u16: u32,
        row_end_u16: u32,
    ) -> Option<usize> {
        let search_slice = &self.result.blocks[table_block_idx + 1..];
        if self.blocks_sorted_by_start {
            let rel = search_slice.partition_point(|b| b.start < row_start_u16);
            for (offset, b) in search_slice[rel..].iter().enumerate() {
                if b.start > row_start_u16 {
                    break;
                }
                if b.kind == BlockKind::TableRow as u16
                    && b.depth == 1
                    && b.start == row_start_u16
                    && b.end <= row_end_u16
                {
                    return Some(table_block_idx + 1 + rel + offset);
                }
            }
            None
        } else {
            search_slice.iter().enumerate().find_map(|(offset, b)| {
                (b.kind == BlockKind::TableRow as u16
                    && b.depth == 1
                    && b.start == row_start_u16
                    && b.end <= row_end_u16)
                    .then_some(table_block_idx + 1 + offset)
            })
        }
    }

    /// Scoped partial reparse for an edit strictly inside a standalone
    /// top-level paragraph separated by blank lines.
    #[allow(clippy::too_many_arguments)]
    fn try_scoped_paragraph(
        &mut self,
        range: &Range<usize>,
        replacement: &str,
        removed_u16: u32,
        tl_idx: usize,
        tl: Range<usize>,
        tl_start_u16: u32,
        tl_end_u16: u32,
        para_block_idx: usize,
    ) -> Option<Reparse> {
        // Must be separated from neighbouring blocks by blank lines (or document edges).
        if !has_blank_line_before(&self.text, tl.start) || !has_blank_line_after(&self.text, tl.end)
        {
            return None;
        }
        // Do not allow deleting the trailing newline that separates this
        // paragraph from the blank line below it.
        if tl.end < self.text.len()
            && self.text.as_bytes()[tl.end - 1] == b'\n'
            && range.end > tl.end - 1
        {
            return None;
        }

        let old_para = self.text.get(tl.clone())?;
        if old_para.contains('\r') || replacement.contains('\r') {
            return None;
        }

        let mut new_para =
            String::with_capacity(old_para.len() - (range.end - range.start) + replacement.len());
        new_para.push_str(&self.text[tl.start..range.start]);
        new_para.push_str(replacement);
        new_para.push_str(&self.text[range.end..tl.end]);

        if new_para.is_empty() {
            return None;
        }
        // Guard against frontmatter delimiters at byte 0.
        if tl.start == 0
            && (old_para.starts_with("---")
                || old_para.starts_with("+++")
                || new_para.starts_with("---")
                || new_para.starts_with("+++"))
        {
            return None;
        }
        if !paragraph_slice_is_safe(old_para) || !paragraph_slice_is_safe(&new_para) {
            return None;
        }
        if self.has_link_ref_defs && (old_para.contains('[') || new_para.contains('[')) {
            return None;
        }

        let slice_parsed = parse_checked_with_extensions(&new_para, self.extensions).ok()?;
        let new_para_u16 = count_utf16(&new_para);
        if slice_parsed.top_level.len() != 1
            || slice_parsed.top_level[0] != (0..new_para.len())
            || slice_parsed.blocks.len() != 1
        {
            return None;
        }
        let only_block = slice_parsed.blocks[0];
        if only_block.kind != BlockKind::Paragraph as u16
            || only_block.depth != 0
            || only_block.start != 0
            || only_block.end != new_para_u16
        {
            return None;
        }

        let old_span_range = find_contained_span_range(
            &self.result.spans,
            self.max_span_len,
            tl_start_u16,
            tl_end_u16,
        )?;
        let old_marker_range = find_contained_marker_range(
            &self.result.markers,
            self.max_marker_len,
            tl_start_u16,
            tl_end_u16,
        )?;

        let (slice_strings, span_local_string_idx) =
            extract_slice_strings(&slice_parsed.spans, &slice_parsed.strings)?;
        let string_plan = self.plan_string_reconciliation(
            &self.result.spans[old_span_range.clone()],
            tl_start_u16..tl_end_u16,
            &slice_strings,
        )?;

        let total_records = self
            .result
            .blocks
            .len()
            .checked_add(
                self.result
                    .spans
                    .len()
                    .checked_sub(old_span_range.len())?
                    .checked_add(slice_parsed.spans.len())?,
            )?
            .checked_add(
                self.result
                    .markers
                    .len()
                    .checked_sub(old_marker_range.len())?
                    .checked_add(slice_parsed.markers.len())?,
            )?;
        if total_records > MAX_STRUCTURAL_RECORDS {
            return None;
        }

        // All invariants verified — commit the scoped paragraph splice.
        let added_u16 = count_utf16(replacement);
        let delta_u16 = added_u16 as i64 - removed_u16 as i64;
        let delta_bytes = replacement.len() as i64 - (range.end - range.start) as i64;
        let new_end = range.start + replacement.len();

        let string_map = self.apply_string_plan(string_plan);

        self.text.replace_range(range.clone(), replacement);
        self.utf16.apply_edit(
            &self.text,
            range.start,
            range.end,
            new_end,
            delta_bytes,
            delta_u16,
        );

        if delta_u16 != 0 {
            self.result.blocks[para_block_idx].end = tl_start_u16 + new_para_u16;
            self.max_block_len = self.max_block_len.max(new_para_u16);
            let block_shift_start = if self.blocks_sorted_by_start {
                para_block_idx + 1
            } else {
                0
            };
            for (idx, b) in self.result.blocks[block_shift_start..]
                .iter_mut()
                .enumerate()
            {
                if block_shift_start + idx == para_block_idx {
                    continue;
                }
                if b.start >= tl_end_u16 {
                    b.start = shift_u32(b.start, delta_u16);
                    b.end = shift_u32(b.end, delta_u16);
                } else if b.end >= tl_end_u16 {
                    b.end = shift_u32(b.end, delta_u16);
                }
            }
            for s in &mut self.result.spans[old_span_range.end..] {
                s.start = shift_u32(s.start, delta_u16);
                s.end = shift_u32(s.end, delta_u16);
            }
            for m in &mut self.result.markers[old_marker_range.end..] {
                m.start = shift_u32(m.start, delta_u16);
                m.end = shift_u32(m.end, delta_u16);
            }
        }
        if delta_bytes != 0 {
            self.result.top_level[tl_idx].end =
                shift_usize(self.result.top_level[tl_idx].end, delta_bytes);
            for r in &mut self.result.top_level[tl_idx + 1..] {
                r.start = shift_usize(r.start, delta_bytes);
                r.end = shift_usize(r.end, delta_bytes);
            }
        }

        let translated_spans: Vec<StyleSpan> = slice_parsed
            .spans
            .into_iter()
            .zip(span_local_string_idx)
            .map(|(mut s, local_str)| {
                s.start += tl_start_u16;
                s.end += tl_start_u16;
                if let Some(local_idx) = local_str {
                    s.data = string_map[local_idx];
                }
                self.max_span_len = self.max_span_len.max(s.end.saturating_sub(s.start));
                s
            })
            .collect();
        self.result.spans.splice(old_span_range, translated_spans);

        let translated_markers: Vec<SyntaxMarker> = slice_parsed
            .markers
            .into_iter()
            .map(|mut m| {
                m.start += tl_start_u16;
                m.end += tl_start_u16;
                m.block = para_block_idx as u32;
                self.max_marker_len = self.max_marker_len.max(m.end.saturating_sub(m.start));
                m
            })
            .collect();
        self.result
            .markers
            .splice(old_marker_range, translated_markers);

        Some(Reparse::Scoped(range.start..new_end))
    }

    /// Plans how to reconcile interned strings for a scoped splice so that
    /// `self.result.strings` and every `StyleSpan::data` / `BlockDescriptor::info`
    /// index stay 100% identical to a full `parse_checked`.
    fn plan_string_reconciliation(
        &self,
        old_spans: &[StyleSpan],
        old_range_u16: Range<u32>,
        new_strings: &[String],
    ) -> Option<StringPlan> {
        let mut old_used: Vec<u32> = Vec::new();
        for s in old_spans {
            if span_uses_string_table(s.kind) && !old_used.contains(&s.data) {
                old_used.push(s.data);
            }
        }

        if new_strings.is_empty() && old_used.is_empty() {
            return Some(StringPlan::NoChange);
        }

        if new_strings.len() == old_used.len()
            && old_used.iter().zip(new_strings).all(|(&idx, s)| {
                self.result
                    .strings
                    .get(idx as usize)
                    .is_some_and(|existing| existing == s)
            })
        {
            return Some(StringPlan::RemapOnly(old_used));
        }

        if old_used.is_empty()
            && new_strings
                .iter()
                .all(|s| !self.result.strings.iter().any(|existing| existing == s))
        {
            let next_count = self.result.strings.len().checked_add(new_strings.len())?;
            if next_count > MAX_INTERNED_STRINGS {
                return None;
            }
            let current_bytes: usize = self.result.strings.iter().map(String::len).sum();
            let added_bytes: usize = new_strings.iter().map(String::len).sum();
            if current_bytes.checked_add(added_bytes)? > MAX_TOTAL_STRING_BYTES {
                return None;
            }

            let mut max_before: Option<u32> = None;
            let mut min_after: Option<u32> = None;
            for s in &self.result.spans {
                if !span_uses_string_table(s.kind) {
                    continue;
                }
                if s.start < old_range_u16.start {
                    max_before = Some(max_before.map_or(s.data, |m| m.max(s.data)));
                } else if s.start >= old_range_u16.end {
                    min_after = Some(min_after.map_or(s.data, |m| m.min(s.data)));
                }
            }
            for b in &self.result.blocks {
                if !block_uses_string_table(b.kind, b.info) {
                    continue;
                }
                if b.start < old_range_u16.start {
                    max_before = Some(max_before.map_or(b.info, |m| m.max(b.info)));
                } else if b.start >= old_range_u16.end {
                    min_after = Some(min_after.map_or(b.info, |m| m.min(b.info)));
                }
            }

            let pos = min_after.map_or(self.result.strings.len(), |m| m as usize);
            if max_before.is_some_and(|m| (m as usize) >= pos) {
                return None;
            }
            return Some(StringPlan::InsertAt {
                pos,
                strings: new_strings.to_vec(),
            });
        }

        None
    }

    fn apply_string_plan(&mut self, plan: StringPlan) -> Vec<u32> {
        match plan {
            StringPlan::NoChange => Vec::new(),
            StringPlan::RemapOnly(map) => map,
            StringPlan::InsertAt { pos, strings } => {
                let count = strings.len() as u32;
                let threshold = pos as u32;
                self.result.strings.splice(pos..pos, strings);
                for s in &mut self.result.spans {
                    if span_uses_string_table(s.kind) && s.data >= threshold {
                        s.data += count;
                    }
                }
                for b in &mut self.result.blocks {
                    if block_uses_string_table(b.kind, b.info) && b.info >= threshold {
                        b.info += count;
                    }
                }
                (threshold..threshold + count).collect()
            }
        }
    }
}

fn span_uses_string_table(kind: u16) -> bool {
    kind == SpanKind::Link as u16
        || kind == SpanKind::WikiLink as u16
        || kind == SpanKind::Image as u16
        || kind == SpanKind::FootnoteReference as u16
}

fn block_uses_string_table(kind: u16, info: u32) -> bool {
    info != NO_INFO
        && (kind == BlockKind::CodeBlock as u16
            || kind == BlockKind::MermaidBlock as u16
            || kind == BlockKind::FootnoteDefinition as u16)
}

fn extract_slice_strings(
    spans: &[StyleSpan],
    table: &[String],
) -> Option<(Vec<String>, Vec<Option<usize>>)> {
    let mut strings: Vec<String> = Vec::new();
    let mut indices: Vec<Option<usize>> = Vec::with_capacity(spans.len());
    for s in spans {
        if span_uses_string_table(s.kind) {
            let value = table.get(s.data as usize)?;
            let local = match strings.iter().position(|existing| existing == value) {
                Some(idx) => idx,
                None => {
                    let idx = strings.len();
                    strings.push(value.clone());
                    idx
                }
            };
            indices.push(Some(local));
        } else {
            indices.push(None);
        }
    }
    Some((strings, indices))
}

fn any_marker_touches(markers: &[SyntaxMarker], max_len: u32, low: u32, high: u32) -> bool {
    let end_idx = markers.partition_point(|m| m.start < high);
    let min_start = low.saturating_sub(max_len);
    let start_idx = markers[..end_idx].partition_point(|m| m.start <= min_start);
    markers[start_idx..end_idx]
        .iter()
        .any(|m| m.start < high && m.end > low)
}

fn any_span_touches(spans: &[StyleSpan], max_len: u32, low: u32, high: u32) -> bool {
    let end_idx = spans.partition_point(|s| s.start < high);
    let min_start = low.saturating_sub(max_len);
    let start_idx = spans[..end_idx].partition_point(|s| s.start <= min_start);
    spans[start_idx..end_idx]
        .iter()
        .any(|s| s.start < high && s.end > low)
}

fn find_contained_span_range(
    spans: &[StyleSpan],
    max_len: u32,
    range_start: u32,
    range_end: u32,
) -> Option<Range<usize>> {
    let end_idx = spans.partition_point(|s| s.start < range_end);
    let start_idx = spans[..end_idx].partition_point(|s| s.start < range_start);
    // Verify no span starting before range_start extends into range_start..range_end.
    let min_start = range_start.saturating_sub(max_len);
    let check_from = spans[..start_idx].partition_point(|s| s.start <= min_start);
    if spans[check_from..start_idx]
        .iter()
        .any(|s| s.end > range_start)
    {
        return None;
    }
    // Verify no span in start_idx..end_idx extends past range_end.
    if spans[start_idx..end_idx].iter().any(|s| s.end > range_end) {
        return None;
    }
    Some(start_idx..end_idx)
}

fn find_contained_marker_range(
    markers: &[SyntaxMarker],
    max_len: u32,
    range_start: u32,
    range_end: u32,
) -> Option<Range<usize>> {
    let end_idx = markers.partition_point(|m| m.start < range_end);
    let start_idx = markers[..end_idx].partition_point(|m| m.start < range_start);
    let min_start = range_start.saturating_sub(max_len);
    let check_from = markers[..start_idx].partition_point(|m| m.start <= min_start);
    if markers[check_from..start_idx]
        .iter()
        .any(|m| m.end > range_start)
    {
        return None;
    }
    if markers[start_idx..end_idx]
        .iter()
        .any(|m| m.end > range_end)
    {
        return None;
    }
    Some(start_idx..end_idx)
}

fn has_scoped_hazard_tokens(s: &str) -> bool {
    s.contains("%%") || s.contains("$$") || s.contains("\\[") || s.contains("^[")
}

fn has_blank_line_before(text: &str, start: usize) -> bool {
    if start == 0 {
        return true;
    }
    let prefix = &text[..start];
    let Some(before_last_nl) = prefix.strip_suffix('\n') else {
        return false;
    };
    let prev_line = before_last_nl
        .rfind('\n')
        .map_or(before_last_nl, |i| &before_last_nl[i + 1..]);
    prev_line.bytes().all(|b| b == b' ' || b == b'\t')
}

fn has_blank_line_after(text: &str, end: usize) -> bool {
    if end == text.len() {
        return true;
    }
    let suffix = &text[end..];
    // If the paragraph slice itself ended with `\n`, the very next line in
    // `suffix` must be blank (ending in `\n` or EOF). Otherwise `suffix` must
    // start with `\n` followed by a blank line.
    let rest = if text[..end].ends_with('\n') {
        suffix
    } else if let Some(after_nl) = suffix.strip_prefix('\n') {
        after_nl
    } else {
        return false;
    };
    let next_line = rest.find('\n').map_or(rest, |i| &rest[..i]);
    next_line.bytes().all(|b| b == b' ' || b == b'\t')
}

fn paragraph_slice_is_safe(slice: &str) -> bool {
    if slice.contains("```")
        || slice.contains("~~~")
        || slice.contains("%%")
        || slice.contains("$$")
        || slice.contains("\\[")
        || slice.contains("]:")
        || slice.contains("[^")
        || slice.contains("^[")
    {
        return false;
    }
    for line in slice.lines() {
        let Some(first) = line.as_bytes().first().copied() else {
            return false;
        };
        if matches!(first, b' ' | b'\t' | b'>' | b'#' | b'<' | b':') {
            return false;
        }
    }
    true
}

fn count_utf16(s: &str) -> u32 {
    if s.is_ascii() {
        return s.len() as u32;
    }
    s.encode_utf16().count() as u32
}

fn shift_u32(value: u32, shift: i64) -> u32 {
    (value as i64 + shift).max(0) as u32
}

fn shift_usize(value: usize, shift: i64) -> usize {
    (value as i64 + shift).max(0) as usize
}

/// Whether `text` can be inserted or removed without changing structure.
///
/// Excluded on purpose: `\n`, which creates or destroys lines, and every
/// character that can open a block or an inline construct. An empty string is
/// inert, so a pure deletion of inert text still qualifies.
fn is_inert(text: &str) -> bool {
    text.chars().all(is_inert_char)
}

/// `.` is allowed even though `1.` opens an ordered list: every edit on this
/// path is already clear of the first four columns, so no line start — and so
/// no block marker — can be formed. Excluding it would reject ordinary prose
/// and leave the fast path never firing.
fn is_inert_char(c: char) -> bool {
    c.is_alphanumeric()
        || matches!(
            c,
            ' ' | '.' | ',' | ';' | ':' | '\'' | '"' | '?' | '!' | '(' | ')'
        )
}

/// Whether `offset` is clear of the first four columns of its line.
///
/// Every CommonMark block marker sits within three spaces of indentation plus
/// the marker character, so an edit past that point cannot introduce one.
fn clear_of_line_start(text: &str, offset: usize) -> bool {
    let line_start = text[..offset].rfind('\n').map_or(0, |i| i + 1);
    offset.saturating_sub(line_start) > 4
}

/// Whether the edit makes whitespace the last content before a line or the
/// end of the document.
///
/// CommonMark exposes trailing whitespace as a syntax marker. Shifting can
/// move existing markers but cannot create one, so a replacement such as
/// `"word "` that ends immediately before `\n` must reparse even though all
/// of its characters are otherwise inert.
fn creates_trailing_whitespace(text: &str, edit: &Range<usize>, replacement: &str) -> bool {
    let next = text[edit.end..].chars().next();
    if !matches!(next, None | Some('\n' | '\r')) {
        return false;
    }
    replacement
        .chars()
        .next_back()
        .or_else(|| text[..edit.start].chars().next_back())
        .is_some_and(|c| matches!(c, ' ' | '\t'))
}

/// Whether a block is plain prose — no character that could take part in an
/// inline construct.
///
/// This is what makes shifting safe rather than merely likely. Deleting a
/// space is inert, but in `a *b * c` it would produce `a *b* c` and create
/// emphasis out of nothing. Requiring the whole block to be free of inline
/// delimiters removes that possibility instead of trying to detect it.
///
/// Leading whitespace on any line is also rejected: four spaces make an
/// indented code block, and lazy continuations make indentation meaningful.
fn is_plain_prose(text: &str) -> bool {
    text.lines().all(|line| {
        !line.starts_with(' ') && !line.starts_with('\t') && line.chars().all(is_inert_char)
    })
}

#[cfg(test)]
mod extension_tests {
    use super::*;
    use crate::model::SpanKind;

    #[test]
    fn incremental_edits_preserve_custom_extensions() {
        let custom = SyntaxExtensions::strict_gfm() | SyntaxExtensions::HIGHLIGHTS;
        let mut doc =
            Document::try_from_str_with_extensions("Hello ==world== #tag", custom).unwrap();
        assert_eq!(doc.extensions(), custom);
        assert!(doc
            .result()
            .spans
            .iter()
            .any(|s| s.kind == SpanKind::Highlight as u16));
        assert!(!doc
            .result()
            .spans
            .iter()
            .any(|s| s.kind == SpanKind::Tag as u16));

        // Trigger a reparse by inserting an Obsidian comment and tag.
        let len = doc.text().len();
        let kind = doc.replace(len..len, " %%hidden%% #extra ==more==");
        assert_eq!(kind, Reparse::Full);
        assert_eq!(doc.extensions(), custom);
        assert_eq!(
            doc.result()
                .spans
                .iter()
                .filter(|s| s.kind == SpanKind::Highlight as u16)
                .count(),
            2
        );
        assert!(!doc
            .result()
            .spans
            .iter()
            .any(|s| s.kind == SpanKind::Comment as u16));
        assert!(!doc
            .result()
            .spans
            .iter()
            .any(|s| s.kind == SpanKind::Tag as u16));
    }
}
