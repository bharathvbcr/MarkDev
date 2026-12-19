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

    let small = math_and_highlight_document(5_000);
    let large = math_and_highlight_document(20_000);
    let options = ExportOptions::default();
    let fastest = |source: &str| {
        let mut best = f64::INFINITY;
        let mut worst: f64 = 0.0;
        for _ in 0..3 {
            let start = Instant::now();
            let fragment = render_fragment(source, &options).expect("benchmark source renders");
            assert!(fragment.html.contains("<mark>"));
            let ms = start.elapsed().as_secs_f64() * 1000.0;
            best = best.min(ms);
            worst = worst.max(ms);
        }
        (best, worst)
    };
    let (t_small, w_small) = fastest(&small);
    let (t_large, w_large) = fastest(&large);
    let ratio = t_large / t_small.max(0.0001);
    println!(
        "[perf] html prep, 4x math+highlight candidates cost {ratio:.2}x time \
         ({t_small:.2}ms -> {t_large:.2}ms; worst {w_small:.2}ms -> {w_large:.2}ms)"
    );
    // Same ceilings as the parse gate above, for the same reasons.
    let ceiling = if cfg!(debug_assertions) { 13.0 } else { 8.0 };
    assert!(
        ratio < ceiling,
        "4x the candidates cost {ratio:.1}x the time — that is superlinear"
    );
}
