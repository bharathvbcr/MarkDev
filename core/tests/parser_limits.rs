use std::ptr;

use markdev::ffi::{
    md_abi_version, md_blocks, md_document_blocks, md_document_free, md_document_len_utf16,
    md_document_markers, md_document_new, md_document_replace, md_document_spans,
    md_document_string, md_document_string_count, md_free, md_markers, md_parse, md_spans,
    md_string, md_string_count, PARSE_ERROR_INTERIOR_NUL, PARSE_ERROR_INVALID_INPUT,
    PARSE_ERROR_NONE, PARSE_ERROR_SOURCE_TOO_LARGE, PARSE_ERROR_STRING_TOO_LONG,
    PARSE_ERROR_TOO_DEEP,
};
use markdev::md::{
    parse_checked, BlockKind, ParseError, SpanKind, MAX_DOCUMENT_BYTES, MAX_INTERNED_STRINGS,
    MAX_INTERNED_STRING_BYTES, MAX_PARSE_NESTING, MAX_STRUCTURAL_RECORDS, MAX_TOTAL_STRING_BYTES,
    NO_INFO,
};

#[test]
fn panic_on_rejection_parse_is_not_exported_to_untrusted_callers() {
    let crate_root = include_str!("../src/lib.rs");
    let markdown_module = include_str!("../crates/markdev-md/src/lib.rs");
    let parser = include_str!("../crates/markdev-md/src/parse.rs");

    assert!(
        !crate_root.contains("pub use md::{parse,"),
        "the crate root must expose only the checked parser"
    );
    assert!(
        !markdown_module.contains("pub use parse::{parse,"),
        "the Markdown module must expose only the checked parser"
    );
    assert!(
        !parser.contains("pub fn parse(source:"),
        "the panic-on-refusal parser must not remain reachable through its public module"
    );
}

#[test]
fn one_shot_parse_accepts_exactly_the_limit_and_rejects_plus_one() {
    let exact = vec![b'a'; MAX_DOCUMENT_BYTES];
    let accepted = unsafe { md_parse(exact.as_ptr(), exact.len(), ptr::null()) };
    assert!(!accepted.is_null());
    unsafe { md_free(accepted) };

    let oversized = vec![b'a'; MAX_DOCUMENT_BYTES + 1];
    let rejected = unsafe { md_parse(oversized.as_ptr(), oversized.len(), ptr::null()) };
    assert!(rejected.is_null(), "a +1 document must not be parsed");
}

#[test]
fn parse_null_pointer_is_valid_only_for_empty_input() {
    let empty = unsafe { md_parse(ptr::null(), 0, ptr::null()) };
    assert!(
        !empty.is_null(),
        "null plus zero is the canonical empty slice"
    );
    unsafe { md_free(empty) };

    assert!(unsafe { md_parse(ptr::null(), 1, ptr::null()) }.is_null());
}

#[test]
fn incremental_construction_rejects_invalid_pairs_and_oversized_input() {
    assert_eq!(md_abi_version(), 5);

    let mut error = u8::MAX;
    let empty = unsafe { md_document_new(ptr::null(), 0, ptr::null(), &mut error) };
    assert!(!empty.is_null());
    assert_eq!(error, PARSE_ERROR_NONE);
    unsafe { md_document_free(empty) };

    assert!(unsafe { md_document_new(ptr::null(), 1, ptr::null(), &mut error) }.is_null());
    assert_eq!(error, PARSE_ERROR_INVALID_INPUT);

    let oversized = vec![b'a'; MAX_DOCUMENT_BYTES + 1];
    assert!(unsafe {
        md_document_new(oversized.as_ptr(), oversized.len(), ptr::null(), &mut error)
    }
    .is_null());
    assert_eq!(error, PARSE_ERROR_SOURCE_TOO_LARGE);
}

#[test]
fn incremental_plus_one_edit_is_rejected_without_mutating_the_document() {
    let exact = vec![b'a'; MAX_DOCUMENT_BYTES];
    let mut error = u8::MAX;
    let document = unsafe { md_document_new(exact.as_ptr(), exact.len(), ptr::null(), &mut error) };
    assert!(!document.is_null());
    assert_eq!(error, PARSE_ERROR_NONE);
    let before = unsafe { md_document_len_utf16(document) };

    let replacement = b"bb";
    let status = unsafe {
        md_document_replace(
            document,
            before - 1,
            before,
            replacement.as_ptr(),
            replacement.len(),
            &mut error,
        )
    };

    assert_eq!(status, 0, "oversized edits must report rejection");
    assert_eq!(error, PARSE_ERROR_SOURCE_TOO_LARGE);
    assert_eq!(
        unsafe { md_document_len_utf16(document) },
        before,
        "rejection must be atomic"
    );
    unsafe { md_document_free(document) };
}

#[test]
fn incremental_replacement_pointer_pairs_and_utf8_are_rejected_atomically() {
    let source = b"plain prose";
    let document =
        unsafe { md_document_new(source.as_ptr(), source.len(), ptr::null(), ptr::null_mut()) };
    assert!(!document.is_null());
    let before = unsafe { md_document_len_utf16(document) };

    let mut error = u8::MAX;
    let empty_status = unsafe { md_document_replace(document, 2, 2, ptr::null(), 0, &mut error) };
    assert!(
        empty_status == 1 || empty_status == 2,
        "null plus zero is a valid empty replacement"
    );
    assert_eq!(error, PARSE_ERROR_NONE);
    assert_eq!(unsafe { md_document_len_utf16(document) }, before);

    assert_eq!(
        unsafe { md_document_replace(document, 2, 2, ptr::null(), 1, &mut error) },
        0
    );
    assert_eq!(error, PARSE_ERROR_INVALID_INPUT);
    assert_eq!(unsafe { md_document_len_utf16(document) }, before);

    let invalid_utf8 = [0xff_u8];
    assert_eq!(
        unsafe { md_document_replace(document, 2, 2, invalid_utf8.as_ptr(), 1, &mut error) },
        0
    );
    assert_eq!(error, PARSE_ERROR_INVALID_INPUT);
    assert_eq!(
        unsafe { md_document_len_utf16(document) },
        before,
        "every rejected replacement must preserve the old document"
    );
    unsafe { md_document_free(document) };
}

#[test]
fn parser_accepts_the_nesting_boundary_and_rejects_the_next_frame() {
    // The paragraph itself is one open frame in addition to its blockquotes.
    let exact = format!("{}text", "> ".repeat(MAX_PARSE_NESTING - 1));
    assert!(parse_checked(&exact).is_ok());

    let too_deep = format!("{}text", "> ".repeat(MAX_PARSE_NESTING));
    assert_eq!(parse_checked(&too_deep), Err(ParseError::TooDeep));
}

#[test]
fn parser_rejects_the_first_structural_record_past_the_cap() {
    // One paragraph block plus one tag span per token: the first source lands
    // exactly on the combined cap without spending marker or string records.
    let exact = format!("{}#a", "#a ".repeat(MAX_STRUCTURAL_RECORDS - 2));
    let parsed = parse_checked(&exact).expect("exact structural bound");
    assert_eq!(
        parsed.blocks.len() + parsed.spans.len() + parsed.markers.len(),
        MAX_STRUCTURAL_RECORDS
    );

    let oversized = format!("{exact} #b");
    assert_eq!(
        parse_checked(&oversized),
        Err(ParseError::TooManyRecords),
        "the first excess record must reject the whole parse"
    );
}

#[test]
fn individual_interned_strings_are_bounded_before_copying() {
    // Non-degrading interned strings (such as fenced code info strings) still
    // enforce MAX_INTERNED_STRING_BYTES.
    let exact_lang = "a".repeat(MAX_INTERNED_STRING_BYTES);
    let exact = format!("```{exact_lang}\ncode\n```\n");
    assert!(parse_checked(&exact).is_ok());

    let oversized_lang = "a".repeat(MAX_INTERNED_STRING_BYTES + 1);
    let oversized = format!("```{oversized_lang}\ncode\n```\n");
    assert_eq!(parse_checked(&oversized), Err(ParseError::StringTooLong));
}

#[test]
fn oversized_link_and_image_destinations_degrade_to_no_info() {
    // A 50 KiB inline base64 image and an oversized URL must degrade per
    // construct without aborting the parse or losing surrounding structure.
    let base64_payload = "A".repeat(50 * 1024);
    let long_url = format!(
        "https://example.com/{}",
        "q".repeat(MAX_INTERNED_STRING_BYTES + 128)
    );
    let source = format!(
        "# Heading\n\n![diagram](data:image/png;base64,{base64_payload})\n\n[long]({long_url})\n\n**bold** [ok](https://example.com)\n"
    );
    let parsed = parse_checked(&source).expect("oversized destinations must degrade gracefully");

    assert!(parsed
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::Heading as u16));
    assert!(parsed
        .spans
        .iter()
        .any(|s| s.kind == SpanKind::Strong as u16));

    let image = parsed
        .spans
        .iter()
        .find(|s| s.kind == SpanKind::Image as u16)
        .expect("image span");
    assert_eq!(
        image.data, NO_INFO,
        "oversized base64 image destination must degrade to NO_INFO"
    );

    let links: Vec<_> = parsed
        .spans
        .iter()
        .filter(|s| s.kind == SpanKind::Link as u16)
        .collect();
    assert_eq!(links.len(), 2);
    assert_eq!(
        links[0].data, NO_INFO,
        "oversized link destination must degrade to NO_INFO"
    );
    assert_ne!(
        links[1].data, NO_INFO,
        "ordinary link in the same document must still intern"
    );
    assert_eq!(
        parsed.strings[links[1].data as usize],
        "https://example.com"
    );
}

#[test]
fn aggregate_interned_string_bytes_are_bounded() {
    fn document(string_count: usize, trailing: bool) -> String {
        let mut source = String::new();
        for index in 0..string_count {
            let prefix = format!("{index:04x}");
            let target = format!(
                "{prefix}{}",
                "a".repeat(MAX_INTERNED_STRING_BYTES - prefix.len())
            );
            source.push_str("```");
            source.push_str(&target);
            source.push_str("\nx\n```\n");
        }
        if trailing {
            source.push_str("```overflow\nx\n```\n");
        }
        source
    }

    let exact_count = MAX_TOTAL_STRING_BYTES / MAX_INTERNED_STRING_BYTES;
    let exact = document(exact_count, false);
    let parsed = parse_checked(&exact).expect("exact aggregate string bound");
    assert_eq!(
        parsed.strings.iter().map(String::len).sum::<usize>(),
        MAX_TOTAL_STRING_BYTES
    );

    let oversized = document(exact_count, true);
    assert_eq!(
        parse_checked(&oversized),
        Err(ParseError::TooManyStringBytes)
    );

    // Once the string table is full, a trailing link/image degrades to NO_INFO
    // instead of aborting the parse.
    let with_degraded_link = format!("{exact}[x](overflow)\n");
    let degraded = parse_checked(&with_degraded_link).expect("full string table degrades links");
    let link = degraded
        .spans
        .iter()
        .find(|s| s.kind == SpanKind::Link as u16)
        .expect("degraded link span");
    assert_eq!(link.data, NO_INFO);
}

#[test]
fn distinct_interned_string_count_is_bounded() {
    fn document(count: usize) -> String {
        let mut source = String::with_capacity(count * 24);
        for index in 0..count {
            source.push_str("```v");
            source.push_str(&format!("{index:05x}"));
            source.push_str("\nx\n```\n");
        }
        source
    }

    let exact = document(MAX_INTERNED_STRINGS);
    let parsed = parse_checked(&exact).expect("exact distinct-string bound");
    assert_eq!(parsed.strings.len(), MAX_INTERNED_STRINGS);

    let oversized = document(MAX_INTERNED_STRINGS + 1);
    assert_eq!(parse_checked(&oversized), Err(ParseError::TooManyStrings));
}

#[test]
fn nul_in_text_or_string_bearing_construct_rejects_the_whole_parse() {
    for source in [
        "before\0after",
        "[la\0bel](target)",
        "[label](before\0after)",
        "```ru\0st\ncode\n```",
    ] {
        assert_eq!(parse_checked(source), Err(ParseError::InteriorNul));
        assert!(unsafe { md_parse(source.as_ptr(), source.len(), ptr::null()) }.is_null());
        let mut error = u8::MAX;
        assert!(
            unsafe { md_document_new(source.as_ptr(), source.len(), ptr::null(), &mut error) }
                .is_null()
        );
        assert_eq!(error, PARSE_ERROR_INTERIOR_NUL);
    }
}

#[test]
fn incremental_parser_rejections_preserve_the_complete_previous_state() {
    let source = b"[x](safe)";
    let mut error = u8::MAX;
    let document =
        unsafe { md_document_new(source.as_ptr(), source.len(), ptr::null(), &mut error) };
    assert!(!document.is_null());
    assert_eq!(error, PARSE_ERROR_NONE);
    let before_length = unsafe { md_document_len_utf16(document) };
    assert_eq!(unsafe { md_document_string_count(document) }, 1);

    let oversized_fence = format!(
        "```{}\ncode\n```",
        "a".repeat(MAX_INTERNED_STRING_BYTES + 1)
    );
    assert_eq!(
        unsafe {
            md_document_replace(
                document,
                0,
                before_length,
                oversized_fence.as_ptr(),
                oversized_fence.len(),
                &mut error,
            )
        },
        0
    );
    assert_eq!(error, PARSE_ERROR_STRING_TOO_LONG);
    assert_eq!(unsafe { md_document_len_utf16(document) }, before_length);

    let too_deep = format!("{}text", "> ".repeat(MAX_PARSE_NESTING));
    assert_eq!(
        unsafe {
            md_document_replace(
                document,
                0,
                before_length,
                too_deep.as_ptr(),
                too_deep.len(),
                &mut error,
            )
        },
        0
    );
    assert_eq!(error, PARSE_ERROR_TOO_DEEP);
    assert_eq!(unsafe { md_document_len_utf16(document) }, before_length);

    let nul = b"before\0after";
    assert_eq!(
        unsafe {
            md_document_replace(
                document,
                0,
                before_length,
                nul.as_ptr(),
                nul.len(),
                &mut error,
            )
        },
        0
    );
    assert_eq!(error, PARSE_ERROR_INTERIOR_NUL);
    assert_eq!(unsafe { md_document_len_utf16(document) }, before_length);
    assert_eq!(unsafe { md_document_string_count(document) }, 1);
    let mut length = 0usize;
    let string = unsafe { md_document_string(document, 0, &mut length) };
    assert_eq!(
        unsafe { std::slice::from_raw_parts(string, length) },
        b"safe"
    );

    unsafe { md_document_free(document) };
}

#[test]
fn output_accessors_require_writable_count_or_length_pointers() {
    let source = b"[title](destination)";
    let handle = unsafe { md_parse(source.as_ptr(), source.len(), ptr::null()) };
    assert!(!handle.is_null());
    assert!(unsafe { md_spans(handle, ptr::null_mut()) }.is_null());
    assert!(unsafe { md_markers(handle, ptr::null_mut()) }.is_null());
    assert!(unsafe { md_blocks(handle, ptr::null_mut()) }.is_null());
    assert!(unsafe { md_string(handle, 0, ptr::null_mut()) }.is_null());

    let mut count = usize::MAX;
    assert!(unsafe { md_spans(ptr::null(), &mut count) }.is_null());
    assert_eq!(count, 0);
    count = usize::MAX;
    assert!(unsafe { md_markers(ptr::null(), &mut count) }.is_null());
    assert_eq!(count, 0);
    count = usize::MAX;
    assert!(unsafe { md_blocks(ptr::null(), &mut count) }.is_null());
    assert_eq!(count, 0);
    assert_eq!(unsafe { md_string_count(ptr::null()) }, 0);
    let mut length = usize::MAX;
    assert!(unsafe { md_string(ptr::null(), 0, &mut length) }.is_null());
    assert_eq!(length, 0);
    unsafe { md_free(handle) };

    let document =
        unsafe { md_document_new(source.as_ptr(), source.len(), ptr::null(), ptr::null_mut()) };
    assert!(!document.is_null());
    assert!(unsafe { md_document_spans(document, ptr::null_mut()) }.is_null());
    assert!(unsafe { md_document_markers(document, ptr::null_mut()) }.is_null());
    assert!(unsafe { md_document_blocks(document, ptr::null_mut()) }.is_null());
    assert!(unsafe { md_document_string(document, 0, ptr::null_mut()) }.is_null());

    count = usize::MAX;
    assert!(unsafe { md_document_spans(ptr::null(), &mut count) }.is_null());
    assert_eq!(count, 0);
    count = usize::MAX;
    assert!(unsafe { md_document_markers(ptr::null(), &mut count) }.is_null());
    assert_eq!(count, 0);
    count = usize::MAX;
    assert!(unsafe { md_document_blocks(ptr::null(), &mut count) }.is_null());
    assert_eq!(count, 0);
    assert_eq!(unsafe { md_document_string_count(ptr::null()) }, 0);
    length = usize::MAX;
    assert!(unsafe { md_document_string(ptr::null(), 0, &mut length) }.is_null());
    assert_eq!(length, 0);
    unsafe { md_document_free(document) };
}

// ---------------------------------------------------------------------------
// The ordering the Swift bridge is entitled to assume
// ---------------------------------------------------------------------------

/// Constructs whose blocks nest, which is where ordering stops being trivial.
const NESTED: &[(&str, &str)] = &[
    ("ordered list", "998. a\n999. b\n1000. c\n"),
    ("bullet list", "- one\n- two\n"),
    ("nested list", "- outer\n  - inner\n    - deeper\n"),
    ("task list", "- [ ] todo\n- [x] done\n"),
    ("table", "| a | b |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n"),
    (
        "table in a list",
        "- item\n\n  | a | b |\n  |---|---|\n  | 1 | 2 |\n",
    ),
    ("display math", "$$\nx^2\n$$\n"),
    ("blockquote", "> quoted\n> more\n"),
    (
        "callout holding a table",
        "> [!NOTE]\n>\n> | a | b |\n> |---|---|\n> | 1 | 2 |\n",
    ),
    (
        "list holding a fence",
        "- item\n\n  ```swift\n  let x = 1\n  ```\n",
    ),
    ("footnote definition", "See[^1].\n\n[^1]: The note.\n"),
];

/// `blocks` is a pre-order walk, and the bridge decodes it on that basis.
///
/// Nothing sorts `blocks` — a descriptor is pushed when its construct *opens*
/// — so a container precedes its contents and, at a shared start, ends later
/// than the child that follows it. Swift's bridge once held blocks to the
/// `(start, end)` rule that spans and markers really are sorted by; every
/// nested construct in this list failed it, the parse was discarded whole, and
/// the editor drew an empty page for an ordinary note.
///
/// Swift now checks only what its binary searches need — that starts never go
/// backwards — because over-strictness there costs a reader their document.
/// The stronger nesting property is real, and it is asserted here instead,
/// where breaking it fails a test.
#[test]
fn blocks_are_emitted_in_pre_order_with_properly_nested_ranges() {
    for (name, source) in NESTED {
        let result = parse_checked(source).expect("nested fixture must satisfy parser contract");
        assert!(!result.blocks.is_empty(), "{name}: parsed to no blocks");

        for pair in result.blocks.windows(2) {
            let (left, right) = (&pair[0], &pair[1]);
            assert!(
                left.start <= right.start,
                "{name}: block starts went backwards ({} then {})",
                left.start,
                right.start
            );
            if left.start == right.start {
                assert!(
                    left.end >= right.end,
                    "{name}: a block sharing a start ended before the one it precedes \
                     ({}..{} then {}..{}) — the container must come first",
                    left.start,
                    left.end,
                    right.start,
                    right.end
                );
            }
        }
    }
}

/// The corpus above must actually contain the overlapping pair.
///
/// A container ending exactly where its only child does satisfies the span
/// rule by coincidence, which is why a one-item list survived the bug while a
/// two-item list did not. Without this, a parser change could stop producing
/// the shape and leave the test above asserting nothing.
#[test]
fn the_nested_corpus_really_contains_a_container_outliving_its_first_child() {
    let found = NESTED.iter().any(|(_, source)| {
        parse_checked(source)
            .expect("nested fixture must satisfy parser contract")
            .blocks
            .windows(2)
            .any(|w| w[0].start == w[1].start && w[0].end > w[1].end)
    });
    assert!(
        found,
        "no block is followed by one starting together and ending sooner — \
         the ordering these tests guard is no longer exercised"
    );
}

/// Spans and markers *are* sorted by `(start, end)`, and Swift relies on it.
#[test]
fn spans_and_markers_are_sorted_by_start_then_end() {
    for (name, source) in NESTED {
        let result = parse_checked(source).expect("nested fixture must satisfy parser contract");
        for pair in result.spans.windows(2) {
            assert!(
                (pair[0].start, pair[0].end) <= (pair[1].start, pair[1].end),
                "{name}: spans are not sorted by (start, end)"
            );
        }
        for pair in result.markers.windows(2) {
            assert!(
                (pair[0].start, pair[0].end) <= (pair[1].start, pair[1].end),
                "{name}: markers are not sorted by (start, end)"
            );
        }
    }
}
