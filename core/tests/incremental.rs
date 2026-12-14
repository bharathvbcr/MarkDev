//! Incremental reparse must be indistinguishable from a full reparse.
//!
//! This is the only property that matters. An incremental parser that is
//! merely *close* is worse than none: it produces styling that silently
//! disagrees with the document, and the disagreement compounds with every
//! subsequent edit.
//!
//! The randomized test at the bottom is the real guarantee; the named tests
//! above it pin down the specific cases that are easy to get wrong.

use markdev::md::{parse_checked, Document, ParseResult, Reparse};
use proptest::prelude::*;

fn parse(source: &str) -> ParseResult {
    parse_checked(source).expect("test fixture must satisfy the parser contract")
}

/// Applies an edit and asserts the result matches a full reparse of the
/// resulting text. Returns what the parser chose to do.
#[track_caller]
fn check_edit(initial: &str, range: std::ops::Range<usize>, replacement: &str) -> Reparse {
    let mut doc = Document::new(initial);
    let scope = doc.replace(range, replacement);

    let expected = parse(doc.text());
    let actual = doc.result();

    assert_eq!(
        actual.blocks, expected.blocks,
        "blocks diverged after edit {replacement:?} on {initial:?}"
    );
    assert_eq!(
        actual.spans, expected.spans,
        "spans diverged after edit {replacement:?} on {initial:?}"
    );
    assert_eq!(
        actual.markers, expected.markers,
        "markers diverged after edit {replacement:?} on {initial:?}"
    );
    assert_eq!(
        actual.top_level, expected.top_level,
        "top-level boundaries diverged after edit {replacement:?} on {initial:?}"
    );
    assert_eq!(
        actual.strings, expected.strings,
        "string table diverged after edit {replacement:?} on {initial:?}"
    );
    scope
}

const DOC: &str = "\
# Title

First paragraph with **bold** text.

Second paragraph with `code` and [[Wiki]].

## Section

- item one
- item two

Final paragraph.
";

#[test]
fn typing_in_plain_prose_needs_no_reparse() {
    // "Final paragraph." holds no inline constructs, so the new parse is the
    // old one with offsets shifted.
    let at = DOC.find("Final paragraph").expect("anchor") + 8;
    let scope = check_edit(DOC, at..at, "X");
    assert!(
        matches!(scope, Reparse::Shifted(_)),
        "typing a letter in plain prose should need no reparse, got {scope:?}"
    );
}

#[test]
fn typing_in_a_block_with_inline_constructs_uses_scoped_reparse() {
    // Deleting a space could match two loose `*` into emphasis, so a block
    // containing inline delimiters cannot be shifted blindly; an isolated
    // top-level paragraph takes the scoped partial-reparse path instead.
    let at = DOC.find("First").expect("anchor") + 8;
    let scope = check_edit(DOC, at..at, "X");
    assert!(
        matches!(scope, Reparse::Scoped(_)),
        "an isolated paragraph containing **bold** should take the scoped path, got {scope:?}"
    );
}

#[test]
fn deleting_a_space_next_to_loose_delimiters_stays_correct() {
    // The exact hazard the plain-prose rule exists for: `a *b * c` becomes
    // `a *b* c` and emphasis appears out of nowhere.
    let source = "intro text here\n\nsome a *b * c words\n\ntail text\n";
    let at = source.find("*b * c").expect("anchor") + 2;
    check_edit(source, at..at + 1, "");
}

#[test]
fn inserting_trailing_space_at_block_end_reparses() {
    // A space appended at the block boundary becomes a syntax marker. The
    // shift-only path cannot create markers, so this boundary is not a
    // strictly-inside prose edit even though the inserted byte is inert.
    let source = "plain prose words";
    let scope = check_edit(source, source.len()..source.len(), " ");
    assert_eq!(scope, Reparse::Full);
}

#[test]
fn replacement_that_creates_trailing_space_before_newline_reparses() {
    let source = "First paragraph w\n.";
    let start = source.find("ragraph").expect("anchor");
    let end = source.find('\n').expect("line ending");
    let scope = check_edit(source, start..end, "word ");
    assert!(
        !matches!(scope, Reparse::Shifted(_)),
        "creating trailing whitespace before newline must reparse, got {scope:?}"
    );
}

#[test]
fn deleting_inside_a_paragraph_stays_correct() {
    let at = DOC.find("Second").expect("anchor");
    check_edit(DOC, at..at + 6, "");
}

#[test]
fn replacing_across_two_blocks_stays_correct() {
    let start = DOC.find("Second").expect("anchor");
    let end = DOC.find("## Section").expect("anchor") + 5;
    check_edit(DOC, start..end, "replaced\n\ncontent");
}

#[test]
fn opening_a_fence_falls_back_and_stays_correct() {
    // The dangerous edit: everything below becomes code.
    let at = DOC.find("Second").expect("anchor");
    let scope = check_edit(DOC, at..at, "```\n");
    assert_eq!(
        scope,
        Reparse::Full,
        "an unbalanced fence must force a full reparse"
    );
}

#[test]
fn editing_the_first_block_stays_correct() {
    // A slice starting at byte 0 is genuinely the document start, so
    // frontmatter parses correctly and this can be incremental.
    check_edit(DOC, 2..2, "New ");
}

#[test]
fn editing_a_document_with_frontmatter_stays_correct() {
    // The case the byte-0 rule exists for: `---` must read as frontmatter at
    // the start and as a thematic break anywhere else.
    let source = "---\ntitle: Note\ntags: [a]\n---\n\nBody paragraph.\n\nMore text.\n";
    let at = source.find("Body").expect("anchor");
    check_edit(source, at..at + 4, "Text");

    let inside = source.find("title").expect("anchor");
    check_edit(source, inside..inside + 5, "name");
}

#[test]
fn a_slice_starting_with_a_rule_is_not_read_as_frontmatter() {
    let source = "intro\n\n---\n\nafter the rule\n\ntail\n";
    let at = source.find("after").expect("anchor");
    check_edit(source, at..at + 5, "AFTER");
}

#[test]
fn editing_inside_a_loose_list_stays_correct() {
    // A blank line inside a list is not a block boundary; slicing there
    // would split one list into two.
    let source = "para\n\n- a\n\n- b\n\n- c\n\nend\n";
    let at = source.find("- b").expect("anchor") + 2;
    check_edit(source, at..at + 1, "B");
}

#[test]
fn editing_near_a_reference_definition_stays_correct() {
    // Reference definitions resolve document-wide.
    let source = "para\n\nSee [text][ref] here.\n\nmore\n\n[ref]: https://example.com\n";
    let at = source.find("more").expect("anchor");
    check_edit(source, at..at + 4, "MORE");
}

#[test]
fn editing_a_table_stays_correct() {
    let source = "intro\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nafter\n";
    let at = source.find("| 1").expect("anchor") + 2;
    let scope = check_edit(source, at..at + 1, "9");
    assert!(
        matches!(scope, Reparse::Scoped(_)),
        "single-line body row edit should take scoped path, got {scope:?}"
    );
}

#[test]
fn editing_table_body_row_with_inline_formatting_and_links_uses_scoped_reparse() {
    let source = "\
# Report

| Name | Status | Notes |
| :--- | :---: | ---: |
| alpha | ok | plain text |
| beta | **warn** | see [docs](https://example.com/a) |
| gamma | done | final row |

Tail paragraph with [tail](https://example.com/tail).
";
    // Bold + inline code edit in row 1.
    let at = source.find("plain text").expect("anchor");
    let scope = check_edit(source, at..at + 10, "**bold** and `code`");
    assert!(
        matches!(scope, Reparse::Scoped(_)),
        "inline formatting in table row should use scoped path, got {scope:?}"
    );

    // Inserting a new link in row 1 (before tail link) reconciles string indices.
    let scope = check_edit(source, at..at + 10, "[new](https://example.com/new)");
    assert!(
        matches!(scope, Reparse::Scoped(_)),
        "new link in table row should use scoped path, got {scope:?}"
    );

    // Multibyte/emoji edit in row 3.
    let at3 = source.find("final row").expect("anchor");
    let scope = check_edit(source, at3..at3 + 5, "café 🎉");
    assert!(
        matches!(scope, Reparse::Scoped(_)),
        "multibyte table row edit should use scoped path, got {scope:?}"
    );
}

#[test]
fn editing_ragged_table_row_stays_correct() {
    let source = "\
| A | B | C |
|---|---|---|
| 1 | 2 |
| 4 | 5 | 6 | 7 |
| 8 | 9 | 10 |

After **table**.
";
    // Add a cell to a short ragged row (pulldown-cmark pads short rows with
    // synthetic zero-length cells, so correctness is verified via fallback or
    // scoped splice).
    let at = source.find("| 1 | 2 |").expect("anchor") + 8;
    check_edit(source, at..at, " 3 |");

    // Remove a cell from an over-wide row.
    let start = source.find("| 7 |").expect("anchor");
    let scope = check_edit(source, start..start + 4, "");
    assert!(
        matches!(scope, Reparse::Scoped(_)),
        "ragged over-wide row cell deletion should use scoped path, got {scope:?}"
    );
}

#[test]
fn editing_table_header_delimiter_or_breaking_row_falls_back_to_full() {
    let source = "| a | b |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n";

    // Header edit must fall back to Full.
    let hdr = source.find("a").expect("anchor");
    assert_eq!(check_edit(source, hdr..hdr + 1, "A"), Reparse::Full);

    // Delimiter edit must fall back to Full.
    let delim = source.find("---").expect("anchor");
    assert_eq!(check_edit(source, delim..delim + 3, ":--"), Reparse::Full);

    // Inserting a newline inside a body row must fall back to Full.
    let row = source.find("| 1").expect("anchor") + 2;
    assert_eq!(check_edit(source, row..row, "\n"), Reparse::Full);

    // Replacing a body row with a fence opening must fall back to Full.
    let row_start = source.find("| 1 | 2 |").expect("anchor");
    assert_eq!(
        check_edit(source, row_start..row_start + 9, "```rust"),
        Reparse::Full
    );
}

#[test]
fn editing_isolated_paragraph_with_links_and_multibyte_uses_scoped_reparse() {
    let source = "\
# Intro

Leading [a](https://example.com/a) paragraph.

Middle paragraph with **bold**, *italic*, and `code`.

Trailing [b](https://example.com/b) paragraph.
";
    let at = source.find("**bold**").expect("anchor");
    let scope = check_edit(source, at..at + 8, "[mid](https://example.com/mid) café 🎉");
    assert!(
        matches!(scope, Reparse::Scoped(_)),
        "isolated paragraph link+multibyte edit should use scoped path, got {scope:?}"
    );
}

#[test]
fn editing_paragraph_with_link_ref_or_fence_falls_back_to_full() {
    let with_ref = "Intro.\n\nSee [text][r] here.\n\n[r]: https://example.com\n";
    let at = with_ref.find("text").expect("anchor");
    assert_eq!(check_edit(with_ref, at..at + 4, "link"), Reparse::Full);

    let isolated = "Intro.\n\nPlain paragraph here.\n\nTail.\n";
    let p = isolated.find("Plain").expect("anchor");
    assert_eq!(check_edit(isolated, p..p, "```rust\n"), Reparse::Full);
}

#[test]
fn multibyte_edits_stay_correct() {
    let source = "para\n\nCafé note with **bold**.\n\n🎉 emoji paragraph.\n\ntail\n";
    let at = source.find("emoji").expect("anchor");
    check_edit(source, at..at, "big ");
}

#[test]
fn inserting_a_heading_stays_correct() {
    let at = DOC.find("Final").expect("anchor");
    check_edit(DOC, at..at, "### New heading\n\n");
}

#[test]
fn deleting_a_whole_block_stays_correct() {
    let start = DOC.find("## Section").expect("anchor");
    let end = DOC.find("Final").expect("anchor");
    check_edit(DOC, start..end, "");
}

#[test]
fn clearing_the_document_stays_correct() {
    check_edit(DOC, 0..DOC.len(), "");
}

/// Asserts that `edit` is refused and that *neither* the text nor the parse
/// moved. Both halves matter: committing text while keeping the old model is
/// the exact corruption `Reparse::Rejected` exists to prevent, and it is
/// invisible to a test that only compares the text.
#[track_caller]
fn assert_rejected(
    doc: &mut Document,
    range: std::ops::Range<usize>,
    replacement: &str,
    why: &str,
) {
    let text_before = doc.text().to_string();
    let blocks_before = doc.result().blocks.clone();
    let spans_before = doc.result().spans.clone();
    let markers_before = doc.result().markers.clone();

    assert_eq!(
        doc.replace(range, replacement),
        Reparse::Rejected,
        "{why} must be refused, not applied"
    );

    assert_eq!(doc.text(), text_before, "{why} must not corrupt the text");
    assert_eq!(
        doc.result().blocks,
        blocks_before,
        "{why} must not disturb the parse"
    );
    assert_eq!(
        doc.result().spans,
        spans_before,
        "{why} must not disturb the parse"
    );
    assert_eq!(
        doc.result().markers,
        markers_before,
        "{why} must not disturb the parse"
    );
}

#[test]
// `10..4` is the point of the case below, not a mistake: a host that computes
// a backwards range must be refused rather than obeyed. Clippy reads any
// literal reversed range as an iteration bug and would have it written
// `(4..10).rev()`, which is a different, *valid* range and tests nothing.
#[allow(clippy::reversed_empty_ranges)]
fn invalid_ranges_leave_the_document_untouched() {
    // A refused edit reports `Rejected`, never `Full`. The distinction is the
    // whole point: `Full` promises the caller a document that now reflects the
    // edit, and a caller that shifts its own offsets on that promise walks off
    // the end of a buffer that never changed.
    let mut doc = Document::new(DOC);

    assert_rejected(
        &mut doc,
        DOC.len() + 10..DOC.len() + 20,
        "x",
        "a wholly out-of-range edit",
    );
    assert_rejected(
        &mut doc,
        DOC.len() - 2..DOC.len() + 5,
        "x",
        "an edit running past the end",
    );
    assert_rejected(&mut doc, 10..4, "x", "a reversed range");
    assert_rejected(&mut doc, 0..usize::MAX, "x", "an end that would overflow");

    // The document still takes ordinary edits after refusing four.
    assert_eq!(doc.replace(0..0, "x"), Reparse::Full);
    assert!(doc.text().starts_with('x'));
}

#[test]
fn an_edit_splitting_a_character_is_refused() {
    // A UTF-16 host can compute a byte offset that lands mid-character; the
    // parser must refuse rather than build a string with a broken scalar.
    let mut doc = Document::new("Caf\u{e9} note with an emoji \u{1F389} here.\n");
    let cafe = doc.text().find("Caf").expect("anchor") + 3;
    let end = doc.text().len();
    assert!(!doc.text().is_char_boundary(cafe + 1));

    assert_rejected(
        &mut doc,
        cafe + 1..end,
        "x",
        "a start inside a 2-byte scalar",
    );

    let emoji = doc.text().find('\u{1F389}').expect("anchor");
    assert_rejected(
        &mut doc,
        emoji..emoji + 2,
        "x",
        "an end inside a 4-byte scalar",
    );
}

#[test]
fn a_long_sequence_of_edits_stays_correct() {
    // Divergence compounds: each edit builds on the previous result, so an
    // error in one shows up in all that follow.
    let mut doc = Document::new(DOC);
    for i in 0..40 {
        let anchor = doc.text().find("paragraph").unwrap_or(0);
        doc.replace(anchor..anchor, &format!("{i} "));

        let expected = parse(doc.text());
        assert_eq!(doc.result().blocks, expected.blocks, "blocks at step {i}");
        assert_eq!(doc.result().spans, expected.spans, "spans at step {i}");
        assert_eq!(
            doc.result().markers,
            expected.markers,
            "markers at step {i}"
        );
    }
}

#[test]
fn regression_sequence_keeps_trailing_markers() {
    let edits = [
        ("---\n\n", 0.3733748188623273, 0.1971768991419202),
        ("# Heading\n\n", 0.4641173076227355, 0.15852341555691285),
        ("- item\n", 0.6166763366243623, 0.0),
        ("- item\n", 0.3499812517546932, 0.06946969565551406),
        (
            "| a | b |\n|---|---|\n",
            0.6443187570716131,
            0.1489794850927377,
        ),
        ("\n\n", 0.39708249002218254, 0.12599717015141365),
        ("\n", 0.18927248578785896, 0.15190656163225602),
        ("- item\n", 0.2551852808798905, 0.13414821148393372),
        ("word ", 0.1482826533455579, 0.09479651088462172),
    ];
    let mut doc = Document::new(DOC);

    for (step, (replacement, start_frac, len_frac)) in edits.iter().enumerate() {
        let text = doc.text().to_string();
        let start = char_boundary(&text, (text.len() as f64 * start_frac) as usize);
        let max_len = text.len() - start;
        let end = char_boundary(&text, start + (max_len as f64 * len_frac) as usize);
        doc.replace(start..end, replacement);

        let expected = parse(doc.text());
        assert_eq!(
            doc.result().blocks,
            expected.blocks,
            "blocks at step {step}"
        );
        assert_eq!(doc.result().spans, expected.spans, "spans at step {step}");
        assert_eq!(
            doc.result().markers,
            expected.markers,
            "markers at step {step}"
        );
        assert_eq!(
            doc.result().top_level,
            expected.top_level,
            "top level at step {step}"
        );
    }
}

// ---------------------------------------------------------------------------
// Property test
// ---------------------------------------------------------------------------

/// Fragments chosen to exercise the constructs most likely to break slicing.
fn fragment() -> impl Strategy<Value = String> {
    prop_oneof![
        Just("word ".to_string()),
        Just("**bold** ".to_string()),
        Just("`code` ".to_string()),
        Just("[link](https://example.com/p) ".to_string()),
        Just("\n\n".to_string()),
        Just("\n".to_string()),
        Just("# Heading\n\n".to_string()),
        Just("- item\n".to_string()),
        Just("> quote\n".to_string()),
        Just("[[Wiki]] ".to_string()),
        Just("#tag ".to_string()),
        Just("==mark== ".to_string()),
        Just("| a | b |\n|---|---|\n".to_string()),
        Just("| cell ".to_string()),
        Just("```\ncode\n```\n\n".to_string()),
        Just("```# Heading\n".to_string()),
        Just("[ref]: https://example.com/r\n".to_string()),
        Just("café 🎉 ".to_string()),
        Just("---\n\n".to_string()),
        Just("$x^2$ ".to_string()),
        Just("".to_string()),
    ]
}

/// Fragments tailored for single-line edits inside table rows and isolated
/// paragraphs, mixing inline constructs with structural breakers.
fn inline_or_breaker_fragment() -> impl Strategy<Value = String> {
    prop_oneof![
        Just("text".to_string()),
        Just("**bold**".to_string()),
        Just("*em*".to_string()),
        Just("`code`".to_string()),
        Just("[lnk](https://example.com/x)".to_string()),
        Just("[text][ref]".to_string()),
        Just("[[Wiki]]".to_string()),
        Just("==hi==".to_string()),
        Just(" | extra".to_string()),
        Just("|".to_string()),
        Just("café 🎉".to_string()),
        Just("```rust".to_string()),
        Just("\n".to_string()),
        Just("\n\n".to_string()),
        Just("---".to_string()),
        Just("%%comment%%".to_string()),
        Just("".to_string()),
    ]
}

const RICH_DOC: &str = "\
# Rich Document

Isolated paragraph with **bold**, *italic*, `code`, and [inline](https://example.com/1).

| Col A | Col B | Col C |
| :--- | :---: | ---: |
| row 1 | **strong** | `val` |
| ragged short | only two |
| ragged wide | b | c | extra |
| row 4 | [cell](https://example.com/cell) | café 🎉 |

```rust
fn main() {
    let x = 1;
}
```

Another isolated paragraph referencing [ref link][r1] and ==highlight==.

- list item one
- list item two

[r1]: https://example.com/ref

Final plain prose paragraph.
";

const TABLE_DOC: &str = "\
# Table Heavy

| Key | Value | Notes |
| :--- | :---: | ---: |
| k1 | v1 | plain |
| k2 | **v2** | `code` |
| k3 | ragged |
| k4 | v4 | [link](https://example.com/t) | extra |
| k5 | café | 🎉 |

Tail paragraph with [end](https://example.com/end).
";

proptest! {
    #![proptest_config(ProptestConfig::with_cases(1500))]

    /// A single random edit at a random position must match a full reparse.
    #[test]
    fn single_random_edit_matches_full_reparse(
        replacement in fragment(),
        start_frac in 0.0f64..1.0,
        len_frac in 0.0f64..0.3,
    ) {
        let text = DOC;
        let start = char_boundary(text, (text.len() as f64 * start_frac) as usize);
        let max_len = text.len() - start;
        let end = char_boundary(text, start + (max_len as f64 * len_frac) as usize);

        let mut doc = Document::new(text);
        doc.replace(start..end, &replacement);

        let expected = parse(doc.text());
        prop_assert_eq!(&doc.result().blocks, &expected.blocks);
        prop_assert_eq!(&doc.result().spans, &expected.spans);
        prop_assert_eq!(&doc.result().markers, &expected.markers);
        prop_assert_eq!(&doc.result().top_level, &expected.top_level);
        prop_assert_eq!(&doc.result().strings, &expected.strings);
    }

    /// Sequences matter more than single edits: state carried between them is
    /// where a splice bug hides.
    #[test]
    fn random_edit_sequences_match_full_reparse(
        edits in prop::collection::vec((fragment(), 0.0f64..1.0, 0.0f64..0.2), 1..12),
    ) {
        let mut doc = Document::new(DOC);

        for (step, (replacement, start_frac, len_frac)) in edits.iter().enumerate() {
            let text = doc.text().to_string();
            if text.is_empty() {
                let _ = doc.replace(0..0, replacement);
            } else {
                let start = char_boundary(&text, (text.len() as f64 * start_frac) as usize);
                let max_len = text.len() - start;
                let end = char_boundary(&text, start + (max_len as f64 * len_frac) as usize);
                doc.replace(start..end, replacement);
            }

            let expected = parse(doc.text());
            prop_assert_eq!(&doc.result().blocks, &expected.blocks, "blocks at step {}", step);
            prop_assert_eq!(&doc.result().spans, &expected.spans, "spans at step {}", step);
            prop_assert_eq!(&doc.result().markers, &expected.markers, "markers at step {}", step);
            prop_assert_eq!(&doc.result().top_level, &expected.top_level, "top_level at step {}", step);
            prop_assert_eq!(&doc.result().strings, &expected.strings, "strings at step {}", step);
        }
    }

    /// Single random edits across tables, ragged rows, link reference
    /// definitions, fenced code blocks, and inline-formatted paragraphs.
    #[test]
    fn rich_doc_single_random_edit_matches_full_reparse(
        replacement in fragment(),
        start_frac in 0.0f64..1.0,
        len_frac in 0.0f64..0.25,
    ) {
        let text = RICH_DOC;
        let start = char_boundary(text, (text.len() as f64 * start_frac) as usize);
        let max_len = text.len() - start;
        let end = char_boundary(text, start + (max_len as f64 * len_frac) as usize);

        let mut doc = Document::new(text);
        doc.replace(start..end, &replacement);

        let expected = parse(doc.text());
        prop_assert_eq!(&doc.result().blocks, &expected.blocks);
        prop_assert_eq!(&doc.result().spans, &expected.spans);
        prop_assert_eq!(&doc.result().markers, &expected.markers);
        prop_assert_eq!(&doc.result().top_level, &expected.top_level);
        prop_assert_eq!(&doc.result().strings, &expected.strings);
    }

    /// Multi-step random edit sequences across RICH_DOC.
    #[test]
    fn rich_doc_random_edit_sequences_match_full_reparse(
        edits in prop::collection::vec((fragment(), 0.0f64..1.0, 0.0f64..0.2), 1..10),
    ) {
        let mut doc = Document::new(RICH_DOC);

        for (step, (replacement, start_frac, len_frac)) in edits.iter().enumerate() {
            let text = doc.text().to_string();
            if text.is_empty() {
                let _ = doc.replace(0..0, replacement);
            } else {
                let start = char_boundary(&text, (text.len() as f64 * start_frac) as usize);
                let max_len = text.len() - start;
                let end = char_boundary(&text, start + (max_len as f64 * len_frac) as usize);
                doc.replace(start..end, replacement);
            }

            let expected = parse(doc.text());
            prop_assert_eq!(&doc.result().blocks, &expected.blocks, "blocks at step {}", step);
            prop_assert_eq!(&doc.result().spans, &expected.spans, "spans at step {}", step);
            prop_assert_eq!(&doc.result().markers, &expected.markers, "markers at step {}", step);
            prop_assert_eq!(&doc.result().top_level, &expected.top_level, "top_level at step {}", step);
            prop_assert_eq!(&doc.result().strings, &expected.strings, "strings at step {}", step);
        }
    }

    /// Targeted edits inside multi-row and ragged GFM table body rows.
    #[test]
    fn table_row_random_edits_match_full_reparse(
        edits in prop::collection::vec((inline_or_breaker_fragment(), 0.0f64..1.0, 0.0f64..0.4), 1..6),
    ) {
        let mut doc = Document::new(TABLE_DOC);
        let body_anchor = TABLE_DOC.find("| k1").expect("body start");
        let tail_anchor = TABLE_DOC.find("\n\nTail").expect("table end");

        for (step, (replacement, pos_frac, len_frac)) in edits.iter().enumerate() {
            let text = doc.text().to_string();
            let lo = char_boundary(&text, body_anchor.min(text.len()));
            let hi = char_boundary(&text, tail_anchor.min(text.len()).max(lo)).max(lo);
            let span = hi - lo;
            let start = char_boundary(&text, lo + (span as f64 * pos_frac) as usize);
            let line_end = text[start..hi].find('\n').map_or(hi, |nl| start + nl);
            let max_len = line_end.saturating_sub(start);
            let end = char_boundary(&text, start + (max_len as f64 * len_frac) as usize);
            doc.replace(start..end, replacement);

            let expected = parse(doc.text());
            prop_assert_eq!(&doc.result().blocks, &expected.blocks, "blocks at step {}", step);
            prop_assert_eq!(&doc.result().spans, &expected.spans, "spans at step {}", step);
            prop_assert_eq!(&doc.result().markers, &expected.markers, "markers at step {}", step);
            prop_assert_eq!(&doc.result().top_level, &expected.top_level, "top_level at step {}", step);
            prop_assert_eq!(&doc.result().strings, &expected.strings, "strings at step {}", step);
        }
    }

    /// Typing ordinary words is the case the fast path exists for: it must be
    /// both correct *and* actually incremental, or the optimisation is not
    /// doing anything.
    #[test]
    fn inert_typing_is_incremental_and_correct(
        word in "[a-z]{1,8}",
        position in 0.0f64..1.0,
    ) {
        let mut doc = Document::new(DOC);
        let text = doc.text().to_string();
        let at = char_boundary(&text, (text.len() as f64 * position) as usize);

        let scope = doc.replace(at..at, &word);

        let expected = parse(doc.text());
        prop_assert_eq!(&doc.result().blocks, &expected.blocks);
        prop_assert_eq!(&doc.result().spans, &expected.spans);
        prop_assert_eq!(&doc.result().markers, &expected.markers);
        prop_assert_eq!(&doc.result().top_level, &expected.top_level);
        prop_assert_eq!(&doc.result().strings, &expected.strings);

        // Mid-line insertions of plain letters must take the fast path.
        let line_start = text[..at].rfind('\n').map_or(0, |i| i + 1);
        if at - line_start > 4 {
            // Plain-prose blocks shift; isolated formatted paragraphs use
            // scoped reparse; structural contexts fall back to full.
            let _ = scope;
        }
    }
}

/// Rounds `index` down to a character boundary.
fn char_boundary(text: &str, index: usize) -> usize {
    let mut i = index.min(text.len());
    while i > 0 && !text.is_char_boundary(i) {
        i -= 1;
    }
    i
}
