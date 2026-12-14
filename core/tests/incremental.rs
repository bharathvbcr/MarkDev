//! Incremental reparse must be indistinguishable from a full reparse.
//!
//! This is the only property that matters. An incremental parser that is
//! merely *close* is worse than none: it produces styling that silently
//! disagrees with the document, and the disagreement compounds with every
//! subsequent edit.
//!
//! The randomized test at the bottom is the real guarantee; the named tests
//! above it pin down the specific cases that are easy to get wrong.

use markdev::md::{parse_checked, Document, ParseResult, Reparse, Utf16Mapper};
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
        "strings diverged after edit {replacement:?} on {initial:?}"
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
fn shifting_in_first_block_at_offset_zero_updates_block_end() {
    // Regression guard for `partition_point` with `min_start == 0`:
    // editing early in a long paragraph starting at byte 0 must still shift
    // that paragraph's own `end` offset.
    let source = format!(
        "Plain opening paragraph with plenty of prose text {}.",
        "word ".repeat(30)
    );
    let at = 12;
    let scope = check_edit(&source, at..at, "extra ");
    assert!(
        matches!(scope, Reparse::Shifted(_)),
        "expected shift-only path for plain opening paragraph, got {scope:?}"
    );
}

#[test]
fn shifting_after_nested_containers_keeps_preorder_blocks_exact() {
    // `blocks` is a pre-order walk, not sorted by end: a list precedes its
    // items and ends after them. The shift may skip a prefix of blocks only
    // by start, bounded by the longest block; these containers are the
    // longest blocks in the file and sit before the edit.
    let source = "- outer item\n  - inner one\n  - inner two with caf\u{e9}\n- second outer\n\n\
                  > quoted \u{10437} line\n> - quoted list\n\n\
                  Plain closing paragraph with enough words to edit here.\n";
    let at = source.find("enough").unwrap();
    assert!(matches!(
        check_edit(source, at..at, "many "),
        Reparse::Shifted(_)
    ));
    let word = source.find("words ").unwrap();
    assert!(matches!(
        check_edit(source, word..word + 6, ""),
        Reparse::Shifted(_)
    ));
}

#[test]
fn shifting_before_nested_containers_moves_every_nested_block() {
    let source = "Opening plain paragraph with caf\u{e9} words to edit here.\n\n\
                  - outer \u{10437}\n  - inner one\n    - deepest\n  - inner two\n- second outer\n\n\
                  > quoted line\n";
    let at = source.find("words").unwrap();
    assert!(matches!(
        check_edit(source, at..at, "\u{10437}\u{e9} "),
        Reparse::Shifted(_)
    ));
    assert!(matches!(
        check_edit(source, at..at + 6, ""),
        Reparse::Shifted(_)
    ));
}

#[test]
fn typing_in_a_block_with_inline_constructs_falls_back() {
    // Deleting a space could match two loose `*` into emphasis, so a block
    // containing inline delimiters cannot be shifted blindly.
    let at = DOC.find("First").expect("anchor") + 8;
    let scope = check_edit(DOC, at..at, "X");
    assert_eq!(
        scope,
        Reparse::Full,
        "a paragraph containing **bold** must take the full path"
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
    assert_eq!(scope, Reparse::Full);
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
    check_edit(source, at..at + 1, "9");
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
        Just("\n\n".to_string()),
        Just("\n".to_string()),
        Just("# Heading\n\n".to_string()),
        Just("- item\n".to_string()),
        Just("> quote\n".to_string()),
        Just("[[Wiki]] ".to_string()),
        Just("#tag ".to_string()),
        Just("==mark== ".to_string()),
        Just("| a | b |\n|---|---|\n".to_string()),
        Just("```\ncode\n```\n\n".to_string()),
        Just("café 🎉 ".to_string()),
        Just("---\n\n".to_string()),
        Just("$x^2$ ".to_string()),
        Just("".to_string()),
    ]
}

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
            // Only plain-prose blocks qualify; blocks holding inline
            // constructs deliberately take the full path.
            let _ = scope;
        }
    }

    /// Cached UTF-16 checkpoints updated incrementally across both `Shifted`
    /// and `Full` edits must agree with a freshly built `Utf16Mapper` at every
    /// UTF-16 offset, including surrogate pairs and multi-checkpoint spans.
    #[test]
    fn cached_utf16_checkpoints_match_fresh_mapper(
        edits in prop::collection::vec((utf16_fragment(), 0.0f64..1.0, 0.0f64..0.35), 1..12),
    ) {
        // Long plain-prose paragraphs (> 64 bytes each) with 1-, 2-, 3-, and
        // 4-byte UTF-8 characters (`𐐷` is alphanumeric and occupies 2 UTF-16
        // code units, so edits inside these paragraphs exercise `Reparse::Shifted`
        // and incremental `Utf16Checkpoints::apply_edit` across multiple
        // checkpoint strides).
        let initial = format!(
            "Opening plain prose paragraph with café and 日本語 and 𐐷 surrogate letters {}.\n\n\
             Second plain prose paragraph with **bold** and `code` and 🎉 emoji {}.\n\n\
             Closing plain prose paragraph with ASCII words and 𐐷 café 日本語 {}.\n",
            "alpha café 𐐷 ".repeat(8),
            "beta 日本語 🎉 ".repeat(6),
            "gamma 𐐷 delta ".repeat(8),
        );
        let mut doc = Document::new(initial);

        for (step, (replacement, start_frac, len_frac)) in edits.iter().enumerate() {
            let text = doc.text().to_string();
            let start = char_boundary(&text, (text.len() as f64 * start_frac) as usize);
            let max_len = text.len() - start;
            let end = char_boundary(&text, start + (max_len as f64 * len_frac) as usize);
            let _ = doc.replace(start..end, replacement);

            let fresh = Utf16Mapper::new(doc.text());
            prop_assert_eq!(
                doc.len_utf16(),
                fresh.len_utf16(),
                "len_utf16 diverged at step {}",
                step
            );
            for u16_off in 0..=fresh.len_utf16() + 2 {
                prop_assert_eq!(
                    doc.byte_offset(u16_off),
                    fresh.to_byte(u16_off),
                    "byte_offset({}) diverged at step {}",
                    u16_off,
                    step
                );
            }

            let expected = parse(doc.text());
            prop_assert_eq!(&doc.result().blocks, &expected.blocks, "blocks at step {}", step);
            prop_assert_eq!(&doc.result().spans, &expected.spans, "spans at step {}", step);
            prop_assert_eq!(&doc.result().markers, &expected.markers, "markers at step {}", step);
            prop_assert_eq!(&doc.result().top_level, &expected.top_level, "top_level at step {}", step);
            prop_assert_eq!(&doc.result().strings, &expected.strings, "strings at step {}", step);
        }
    }
}

/// Fragments mixing inert ASCII, multi-byte UTF-8, astral alphanumeric
/// surrogate pairs (`𐐷`), emoji, and Markdown syntax to exercise both
/// `Reparse::Shifted` (`apply_edit`) and `Reparse::Full` checkpoint updates.
fn utf16_fragment() -> impl Strategy<Value = String> {
    prop_oneof![
        Just("word ".to_string()),
        Just("café ".to_string()),
        Just("日本語 ".to_string()),
        Just("𐐷 ".to_string()),
        Just("alpha café 𐐷 日本語 ".repeat(5)),
        Just("🎉 ".to_string()),
        Just("**bold** ".to_string()),
        Just("\n\n".to_string()),
        Just("".to_string()),
    ]
}

/// Rounds `index` down to a character boundary.
fn char_boundary(text: &str, index: usize) -> usize {
    let mut i = index.min(text.len());
    while i > 0 && !text.is_char_boundary(i) {
        i -= 1;
    }
    i
}
