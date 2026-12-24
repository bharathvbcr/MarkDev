//! Parse-speed gate.
//!
//! Run in release — a debug build of the parser is roughly an order of
//! magnitude slower, so a debug measurement says nothing about what the
//! editor will actually feel like:
//!
//! ```sh
//! cargo test --locked --release --test performance -- --nocapture
//! ```
//!
//! The budget is one 60fps frame (16.6ms) for a full parse of a large
//! document. Incremental reparse will make the common case far cheaper, but
//! the full parse still runs on open and must not stall the window.

use std::hint::black_box;

use markdev::md::parse::options;
use markdev::parse_checked;

mod timing;

use timing::{assert_scales_linearly, Turn};

/// A document shaped like real writing rather than one repeated line, since
/// headings, code fences, and inline spans all cost differently.
fn large_document(lines: usize) -> String {
    let mut out: Vec<String> = Vec::with_capacity(lines);
    let mut i = 0;
    while out.len() < lines {
        out.push(format!("## Section {i}"));
        out.push(String::new());
        out.push(format!(
            "Body with **bold**, *italic*, `code`, and [[Wiki Link {i}]]."
        ));
        out.push(format!(
            "Tagged #section{i} and ==highlighted== for good measure."
        ));
        out.push(String::new());
        out.push(format!("- [ ] task {i}"));
        out.push(format!("  - nested detail {i} with **emphasis**"));
        out.push(format!("    - third-level note {i} and `inline_{i}`"));
        out.push(format!("- item with [a link](https://example.com/{i})"));
        out.push(String::new());
        out.push("| Metric | Value | Notes |".to_string());
        out.push("| --- | :---: | ---: |".to_string());
        out.push(format!("| row {i} | `{i}` | **ok** |"));
        out.push(format!("| next {i} | *item* | {} |", i + 1));
        out.push(String::new());
        out.push("```swift".to_string());
        out.push(format!("let value{i} = {i};"));
        out.push("```".to_string());
        out.push(String::new());
        out.push("> [!NOTE]".to_string());
        out.push(format!("> A callout in section {i}."));
        out.push(String::new());
        i += 1;
    }
    out.truncate(lines);
    out.join("\n")
}

#[test]
fn full_parse_of_ten_thousand_lines_fits_in_a_frame() {
    let turn = Turn::take();
    let source = large_document(10_000);
    let parse = Box::new(|| {
        let result = parse_checked(&source).expect("benchmark source must satisfy parser contract");
        // Consume the result so the optimiser cannot elide the parse.
        assert!(!result.blocks.is_empty());
    });
    let [timing] = turn.time_millis(7, [parse]);
    // On the wall clock: a frame is late whatever delayed it.
    let median = timing.wall.median;

    println!("[perf] full parse of 10k lines: {median:.2}ms");

    if cfg!(debug_assertions) {
        // Debug builds are not the shipping configuration; assert only that
        // nothing pathological (quadratic behaviour) has crept in.
        assert!(
            median < 500.0,
            "debug parse took {median:.2}ms — suspiciously slow even for debug"
        );
    } else {
        assert!(
            median < 16.6,
            "release parse took {median:.2}ms, over one 60fps frame"
        );
    }
}

/// The most that 4x the input may cost, for every scaling gate here.
///
/// True quadratic behaviour costs ~16x for 4x input, in either profile.
/// Release holds the tight line — it is the shipping configuration and
/// measures ~4x. An unoptimised build amplifies constant factors
/// (allocator thresholds, cache pressure from fat stack frames) well
/// before complexity does; measured ~10.5x here on an idle machine,
/// while release measures the same document pair at ~4x. The debug
/// ceiling therefore sits above that noise floor but far below 16x, so a
/// genuine quadratic path still trips it in both profiles.
const SCALING_CEILING: f64 = if cfg!(debug_assertions) { 13.0 } else { 8.0 };

#[test]
fn parse_scales_linearly_not_quadratically() {
    // Quadrupling the input must not cost sixteen times as much. This is the
    // guard that would have caught the quadratic marker lookup early.
    let turn = Turn::take();
    let small = large_document(2_000);
    let large = large_document(8_000);

    let timings = turn.time_millis(
        if cfg!(debug_assertions) { 5 } else { 15 },
        [&small, &large].map(|source| {
            Box::new(move || {
                black_box(parse_checked(source).expect("benchmark source satisfies the parser"));
            }) as timing::Body<'_>
        }),
    );
    assert_scales_linearly("[perf] parse", timings, SCALING_CEILING);
}

/// RUSTSEC-2026-0433: with wikilinks on, pulldown-cmark before 0.13.6 scanned
/// nested `![[ … ]]` again from every opener, which is quadratic.
///
/// The parser alone is timed, since the document stops at one of our own caps.
#[test]
fn nested_wikilinks_scale_linearly() {
    let turn = Turn::take();
    let nested = |n: usize| format!("{}{}", "![[".repeat(n), "]]".repeat(n));
    let (small, large) = (nested(5_000), nested(20_000));
    let timings = turn.time_millis(
        if cfg!(debug_assertions) { 5 } else { 15 },
        [&small, &large].map(|source| {
            Box::new(move || {
                black_box(pulldown_cmark::Parser::new_ext(source, options()).count());
            }) as timing::Body<'_>
        }),
    );
    // An unoptimised parser measures 4x here too, so it needs no more than 10x.
    assert_scales_linearly(
        "[perf] nested wikilinks",
        timings,
        SCALING_CEILING.min(10.0),
    );
    // The production entry point must also finish (Ok or a cap error).
    let _ = parse_checked(&large);
}

/// A note dense with `\(…\)` formulae and `==highlights==` that cross inline
/// markup. HTML export prepares both before rendering, and that preparation
/// once asked "which block owns this position" by walking every block that
/// starts before it — per candidate, so the work grew with the square of the
/// note.
fn math_and_highlight_document(paragraphs: usize) -> String {
    let mut out = String::with_capacity(paragraphs * 64);
    for i in 0..paragraphs {
        out.push_str(&format!(
            "Para {i} has \\(x_{{{i}}}\\) and ==a *b{i}* c== in it.\n\n"
        ));
    }
    out
}

#[test]
fn html_preparation_scales_linearly_in_math_and_highlight_candidates() {
    use markdev::html::{render_fragment, ExportOptions};

    let turn = Turn::take();
    let small = math_and_highlight_document(5_000);
    let large = math_and_highlight_document(20_000);
    let options = ExportOptions::default();

    let timings = turn.time_millis(
        // A pair takes seconds in Debug, and measures 4x against a 13x ceiling.
        if cfg!(debug_assertions) { 2 } else { 5 },
        [&small, &large].map(|source| {
            let options = &options;
            Box::new(move || {
                let fragment = render_fragment(source, options).expect("benchmark source renders");
                assert!(fragment.html.contains("<mark>"));
            }) as timing::Body<'_>
        }),
    );
    assert_scales_linearly(
        "[perf] html prep of math+highlight candidates",
        timings,
        SCALING_CEILING,
    );
}
