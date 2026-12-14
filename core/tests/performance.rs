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

use std::time::Instant;

use markdev::md::{Document, Reparse};
use markdev::parse_checked;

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
        out.push(format!("- item with [a link](https://example.com/{i})"));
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

fn median_millis(iterations: usize, mut body: impl FnMut()) -> f64 {
    let mut samples: Vec<f64> = Vec::with_capacity(iterations);
    for _ in 0..iterations {
        let start = Instant::now();
        body();
        samples.push(start.elapsed().as_secs_f64() * 1000.0);
    }
    samples.sort_by(|a, b| a.partial_cmp(b).expect("no NaN timings"));
    samples[samples.len() / 2]
}

#[test]
fn full_parse_of_ten_thousand_lines_fits_in_a_frame() {
    let source = large_document(10_000);
    let median = median_millis(7, || {
        let result = parse_checked(&source).expect("benchmark source must satisfy parser contract");
        // Consume the result so the optimiser cannot elide the parse.
        assert!(!result.blocks.is_empty());
    });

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

#[test]
fn parse_scales_linearly_not_quadratically() {
    // Doubling the input must not quadruple the time. This is the guard that
    // would have caught the quadratic marker lookup early.
    let small = large_document(2_000);
    let large = large_document(8_000);

    let t_small = median_millis(5, || {
        parse_checked(&small).expect("small benchmark source must satisfy parser contract");
    });
    let t_large = median_millis(5, || {
        parse_checked(&large).expect("large benchmark source must satisfy parser contract");
    });

    let ratio = t_large / t_small.max(0.0001);
    println!("[perf] 4x input cost {ratio:.2}x time ({t_small:.2}ms -> {t_large:.2}ms)");

    // True quadratic behaviour costs ~16x for 4x input, in either profile.
    // Release holds the tight line — it is the shipping configuration and
    // measures ~4x. An unoptimised build amplifies constant factors
    // (allocator thresholds, cache pressure from fat stack frames) well
    // before complexity does; measured ~10.5x here on an idle machine,
    // while release measures the same document pair at ~4x. The debug
    // ceiling therefore sits above that noise floor but far below 16x, so a
    // genuine quadratic path still trips it in both profiles.
    let ceiling = if cfg!(debug_assertions) { 13.0 } else { 8.0 };
    assert!(
        ratio < ceiling,
        "4x the input cost {ratio:.1}x the time — that is superlinear"
    );
}

fn ten_thousand_row_table() -> String {
    let mut out = String::with_capacity(10_000 * 64);
    out.push_str(
        "# Large Table\n\n| ID | Component | Status | Notes |\n| :--- | :--- | :---: | ---: |\n",
    );
    for row in 0..10_000usize {
        out.push_str(&format!(
            "| {row:05} | `core/mod_{row}` | ok | Row {row} benchmark cell text |\n"
        ));
    }
    out.push_str("\nTrailing summary.\n");
    out
}

fn median_replace_millis<F>(iterations: usize, base: &Document, mut edit: F) -> f64
where
    F: FnMut(&mut Document),
{
    let mut samples: Vec<f64> = Vec::with_capacity(iterations);
    for _ in 0..iterations {
        let mut doc = base.clone();
        let start = Instant::now();
        edit(&mut doc);
        samples.push(start.elapsed().as_secs_f64() * 1000.0);
    }
    samples.sort_by(|a, b| a.partial_cmp(b).expect("no NaN timings"));
    samples[samples.len() / 2]
}

#[test]
fn plain_prose_shift_is_fast_on_ten_thousand_lines() {
    let source = format!(
        "Plain prose paragraph for incremental shift measurement without delimiters.\n\n{}",
        large_document(10_000)
    );
    let anchor = source
        .find("Plain prose paragraph")
        .expect("plain prose anchor")
        + 12;
    let base = Document::new(source);

    let shift_median = median_replace_millis(7, &base, |doc| {
        let outcome = doc.replace(anchor..anchor, "word ");
        assert!(
            matches!(outcome, Reparse::Shifted(_)),
            "plain prose edit must stay on Reparse::Shifted, got {outcome:?}"
        );
    });

    println!("[perf] 10k-line plain prose shift: {shift_median:.4}ms");

    if cfg!(debug_assertions) {
        assert!(
            shift_median < 25.0,
            "debug plain prose shift took {shift_median:.2}ms"
        );
    } else {
        assert!(
            shift_median < 1.0,
            "release plain prose shift took {shift_median:.4}ms, over 1.0ms gate"
        );
    }
}

#[test]
fn scoped_reparse_of_table_row_and_isolated_paragraph_fits_in_a_frame() {
    let table_src = ten_thousand_row_table();
    let row_anchor = table_src
        .find("Row 5000 benchmark cell text")
        .expect("mid-table row anchor");
    let table_base = Document::new(table_src);

    let table_median = median_replace_millis(7, &table_base, |doc| {
        let outcome = doc.replace(row_anchor..row_anchor + 8, "**Row 5000** `edited`");
        assert!(
            matches!(outcome, Reparse::Scoped(_)),
            "10k-row table body edit must take Reparse::Scoped, got {outcome:?}"
        );
    });

    let prose_src = format!(
        "# Header\n\nIsolated paragraph with **bold**, *italic*, and `code` tokens.\n\n{}",
        large_document(10_000)
    );
    let para_anchor = prose_src
        .find("**bold**")
        .expect("isolated paragraph anchor");
    let prose_base = Document::new(prose_src);

    let para_median = median_replace_millis(7, &prose_base, |doc| {
        let outcome = doc.replace(
            para_anchor..para_anchor + 8,
            "**strong** [link](https://example.com/x)",
        );
        assert!(
            matches!(outcome, Reparse::Scoped(_)),
            "isolated paragraph inline edit must take Reparse::Scoped, got {outcome:?}"
        );
    });

    let scoped_median = table_median.max(para_median);
    println!(
        "[perf] scoped reparse: table_row={table_median:.3}ms, isolated_para={para_median:.3}ms"
    );

    if cfg!(debug_assertions) {
        assert!(
            scoped_median < 150.0,
            "debug scoped reparse took {scoped_median:.2}ms"
        );
    } else {
        assert!(
            scoped_median < 16.6,
            "release scoped reparse took {scoped_median:.2}ms, over one 60fps frame"
        );
    }
}
