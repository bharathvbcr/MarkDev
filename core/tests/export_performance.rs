//! Export-stage performance gates.
//!
//! Covers the rendering stages beyond `markdev::parse_checked`:
//! - `markdev-html` (`render_document` and `render_fragment`) on 10k mixed,
//!   10k code-heavy, 10k math-heavy, and 20-diagram Mermaid documents.
//! - `markdev-highlight` (100 blocks across 11 languages in UTF-8 and UTF-16,
//!   plus 1k-to-4k Rust linear scaling).
//! - MathML (`pulldown-latex`) typesetting through `markdev-html`.
//! - All six `markdev-html::mermaid` diagram kinds near `MAX_NODES` (128) and
//!   `MAX_EDGES` (256).
//!
//! Run in release mode to enforce the shipping budgets from
//! `core/tests/perf_baselines.json`:
//!
//! ```sh
//! cargo test --locked --release --test export_performance -- --nocapture
//! ```

use std::cell::Cell;
use std::collections::BTreeMap;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use markdev::highlight::{highlight_bytes_checked, highlight_checked};
use markdev::html::mermaid::{render_mermaid_svg, DiagramKind};
use markdev::html::{render_document, render_fragment, ExportOptions};
use serde::Deserialize;

#[derive(Debug, Deserialize)]
struct PerfBaselines {
    scaling_ratio_release_max: f64,
    scaling_ratio_debug_max: f64,
    benchmarks: BTreeMap<String, BenchmarkBudget>,
}

#[derive(Debug, Deserialize)]
struct BenchmarkBudget {
    baseline_ms: f64,
    release_budget_ms: f64,
    release_p95_budget_ms: f64,
    debug_budget_ms: f64,
}

fn baselines() -> &'static PerfBaselines {
    static BASELINES: OnceLock<PerfBaselines> = OnceLock::new();
    BASELINES.get_or_init(|| {
        serde_json::from_str(include_str!("perf_baselines.json"))
            .expect("core/tests/perf_baselines.json must be valid JSON")
    })
}

/// Serializes timed benchmark sections so parallel `cargo test` threads do not
/// contend for CPU cores and distort wall-clock samples.
static BENCH_LOCK: Mutex<()> = Mutex::new(());

/// Summary statistics of a set of timed runs, in milliseconds.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Timing {
    fastest: f64,
    median: f64,
    p95: f64,
    worst: f64,
}

/// Times `iterations` runs of `body` after one warm-up.
///
/// Release gates assert both `median` and `p95` across the 7 release samples so
/// regressions in typical latency or tail latency fail CI instead of hiding
/// behind a single lucky fast sample.
fn time_millis(iterations: usize, body: impl FnMut()) -> Timing {
    let _guard = BENCH_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let origin = Instant::now();
    time_millis_by(|| origin.elapsed(), iterations, body)
}

fn millis(duration: Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

/// [`time_millis`] against any monotonic clock, so its own tests can state how
/// long each run took instead of sleeping and hoping the machine is idle.
fn time_millis_by(now: impl Fn() -> Duration, iterations: usize, mut body: impl FnMut()) -> Timing {
    // One warm-up run initializes static grammar tables and thread-local state
    // so cold-start cost does not skew the sample set.
    body();
    let mut samples: Vec<f64> = Vec::with_capacity(iterations);
    for _ in 0..iterations {
        let start = now();
        body();
        samples.push(millis(now() - start));
    }
    samples.sort_by(|a, b| a.partial_cmp(b).expect("no NaN timings"));
    let len = samples.len();
    let median = if len % 2 == 1 {
        samples[len / 2]
    } else {
        (samples[len / 2 - 1] + samples[len / 2]) / 2.0
    };
    let p95_idx = ((len as f64 * 0.95).ceil() as usize)
        .saturating_sub(1)
        .min(len - 1);
    Timing {
        fastest: samples[0],
        median,
        p95: samples[p95_idx],
        worst: samples[len - 1],
    }
}

fn sample_count() -> usize {
    if cfg!(debug_assertions) {
        1
    } else {
        7
    }
}

fn assert_stage_budget(name: &str, body: impl FnMut()) -> f64 {
    let budget = baselines()
        .benchmarks
        .get(name)
        .unwrap_or_else(|| panic!("missing baseline entry {name:?} in perf_baselines.json"));
    let Timing {
        fastest,
        median,
        p95,
        worst,
    } = time_millis(sample_count(), body);
    if cfg!(debug_assertions) {
        let ceiling = budget.debug_budget_ms;
        println!(
            "[export-perf] {name}: median {median:.3}ms, p95 {p95:.3}ms, fastest {fastest:.3}ms, worst {worst:.3}ms (baseline: {:.3}ms, debug ceiling: {ceiling:.1}ms)",
            budget.baseline_ms
        );
        assert!(
            median < ceiling,
            "{name} median {median:.3}ms (p95 {p95:.3}ms, fastest {fastest:.3}ms, worst {worst:.3}ms) exceeded debug budget of {ceiling:.1}ms (baseline {:.3}ms)",
            budget.baseline_ms
        );
    } else {
        let median_ceiling = budget.release_budget_ms;
        let p95_ceiling = budget.release_p95_budget_ms;
        println!(
            "[export-perf] {name}: median {median:.3}ms, p95 {p95:.3}ms, fastest {fastest:.3}ms, worst {worst:.3}ms (baseline: {:.3}ms, median ceiling: {median_ceiling:.1}ms, p95 ceiling: {p95_ceiling:.1}ms)",
            budget.baseline_ms
        );
        assert!(
            median < median_ceiling,
            "{name} median {median:.3}ms (p95 {p95:.3}ms, fastest {fastest:.3}ms, worst {worst:.3}ms) exceeded release median budget of {median_ceiling:.1}ms (baseline {:.3}ms)",
            budget.baseline_ms
        );
        assert!(
            p95 < p95_ceiling,
            "{name} p95 {p95:.3}ms (median {median:.3}ms, fastest {fastest:.3}ms, worst {worst:.3}ms) exceeded release p95 budget of {p95_ceiling:.1}ms (baseline {:.3}ms)",
            budget.baseline_ms
        );
    }
    median
}

fn mixed_document(lines: usize) -> String {
    let mut out: Vec<String> = Vec::with_capacity(lines);
    let mut i = 0usize;
    while out.len() < lines {
        out.push(format!("## Section {i}"));
        out.push(String::new());
        out.push(format!(
            "Body with **bold**, *italic*, `code`, $x_{i}^2 + y_{i}^2$, and [[Wiki Link {i}]]."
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
        out.push("```rust".to_string());
        out.push(format!("fn item_{i}(n: usize) -> usize {{ n + {i} }}"));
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

fn code_heavy_document(lines: usize) -> String {
    let languages = [
        ("rust", "fn compute(x: i32) -> i32 { let y = x * 2; y + 1 }"),
        (
            "swift",
            "func compute(_ x: Int) -> Int { let y = x * 2; return y + 1 }",
        ),
        (
            "javascript",
            "export function compute(x) { const y = x * 2; return y + 1; }",
        ),
        (
            "typescript",
            "export function compute(x: number): number { return x * 2 + 1; }",
        ),
        (
            "python",
            "def compute(x: int) -> int:\n    return x * 2 + 1",
        ),
        ("go", "func compute(x int) int { y := x * 2; return y + 1 }"),
        ("json", "{\"compute\": true, \"factor\": 2, \"offset\": 1}"),
        (
            "html",
            "<section class=\"code\"><span>compute</span></section>",
        ),
        ("css", ".code { color: #222; background: #fff; }"),
        ("yaml", "name: compute\nfactor: 2\nenabled: true"),
        ("bash", "compute() { echo $(( $1 * 2 + 1 )); }"),
    ];
    let mut out: Vec<String> = Vec::with_capacity(lines);
    let mut i = 0usize;
    while out.len() < lines {
        let (lang, body) = languages[i % languages.len()];
        out.push(format!("### Snippet {i} ({lang})"));
        out.push(format!("```{lang}"));
        for line in body.lines() {
            out.push(line.to_string());
        }
        out.push("```".to_string());
        out.push(String::new());
        i += 1;
    }
    out.truncate(lines);
    out.join("\n")
}

fn math_heavy_document(lines: usize) -> String {
    let mut out: Vec<String> = Vec::with_capacity(lines);
    let mut i = 0usize;
    while out.len() < lines {
        out.push(format!("### Formula {i}"));
        out.push(format!(
            "Inline identity $\\alpha_{i} + \\beta_{i} = \\frac{{{i}}}{{n + 1}}$ and $\\sqrt{{x^2 + {i}}}$."
        ));
        out.push(String::new());
        out.push("$$".to_string());
        out.push(format!(
            "\\sum_{{k=1}}^{{n}} \\frac{{k^{{2}} + {i}}}{{k!}} = \\int_{{0}}^{{1}} x^{{{}}} \\, dx",
            i % 9 + 1
        ));
        out.push("$$".to_string());
        out.push(String::new());
        i += 1;
    }
    out.truncate(lines);
    out.join("\n")
}

fn twenty_mermaid_diagrams_document() -> String {
    let samples = [
        "flowchart TD\n  A[Start] --> B{Valid?}\n  B -->|Yes| C[Export]\n  B -->|No| D[Fallback]\n  C --> E[Done]",
        "sequenceDiagram\n  participant Author\n  participant Core\n  participant Export\n  Author->>Core: Edit Markdown\n  Core->>Export: Render HTML\n  Export-->>Author: Static Document",
        "classDiagram\n  class Document {\n    +String title\n    +render()\n  }\n  class Fragment {\n    +String html\n  }\n  Document --> Fragment : produces",
        "stateDiagram-v2\n  [*] --> Idle\n  Idle --> Parsing : edit\n  Parsing --> Rendered : ok\n  Rendered --> [*]",
        "erDiagram\n  NOTE ||--o{ TAG : carries\n  NOTE ||--o{ LINK : references\n  NOTE {\n    string id PK\n    string title\n  }",
        "gantt\n  title Export Pipeline\n  dateFormat YYYY-MM-DD\n  section Core\n  Parse :done, p1, 2026-01-01, 2d\n  Render :active, r1, after p1, 3d",
    ];
    let mut out = String::new();
    for i in 0..20 {
        out.push_str(&format!("## Diagram {i}\n\n```mermaid\n"));
        out.push_str(samples[i % samples.len()]);
        out.push_str("\n```\n\n");
    }
    out
}

fn highlight_100_blocks() -> Vec<(&'static str, String)> {
    let templates: &[(&'static str, &'static str)] = &[
        (
            "rust",
            "// block\npub fn fib(n: u64) -> u64 {\n    match n {\n        0 | 1 => n,\n        _ => fib(n - 1) + fib(n - 2),\n    }\n}\n",
        ),
        (
            "swift",
            "// block\nstruct EditorState {\n    let title: String = \"MarkDev ✨\"\n    var lines: Int = 42\n}\n",
        ),
        (
            "javascript",
            "// block\nexport const format = (items) => items.map((x, i) => `${i}: ${x}`).join(', ');\n",
        ),
        (
            "typescript",
            "export interface RenderResult {\n    readonly html: string;\n    readonly count: number;\n}\n",
        ),
        (
            "python",
            "def normalize(values: list[int]) -> list[float]:\n    total = sum(values) or 1\n    return [v / total for v in values]\n",
        ),
        (
            "go",
            "package main\nfunc sum(xs []int) int {\n    total := 0\n    for _, x := range xs {\n        total += x\n    }\n    return total\n}\n",
        ),
        (
            "json",
            "{\n  \"name\": \"markdev\",\n  \"version\": 1,\n  \"features\": [\"highlight\", \"mathml\", \"mermaid\"],\n  \"safe\": true\n}\n",
        ),
        (
            "html",
            "<article class=\"note\" data-id=\"42\">\n  <h1>Title</h1>\n  <p>Body with <strong>bold</strong> text.</p>\n</article>\n",
        ),
        (
            "css",
            "/* stylesheet */\n.note pre > code {\n  font-family: monospace;\n  color: #1f2937;\n}\n",
        ),
        (
            "yaml",
            "project: markdev\nversion: 1\nfeatures:\n  - highlight\n  - mathml\n  - mermaid\nenabled: true\n",
        ),
        (
            "bash",
            "#!/usr/bin/env bash\nset -euo pipefail\nfor file in *.md; do\n  echo \"processing $file\"\ndone\n",
        ),
    ];

    (0..100)
        .map(|i| {
            let (lang, body) = templates[i % templates.len()];
            (lang, format!("{body}// block {i}\n"))
        })
        .collect()
}

fn rust_source_lines(lines: usize) -> String {
    let mut out = Vec::with_capacity(lines);
    let mut i = 0usize;
    while out.len() < lines {
        out.push(format!("/// Helper function {i}."));
        out.push(format!(
            "pub fn compute_{i}(input: &[u64], scale: u64) -> u64 {{"
        ));
        out.push(format!("    let mut acc: u64 = {i};"));
        out.push("    for &value in input {".to_string());
        out.push("        acc = acc.wrapping_add(value.wrapping_mul(scale));".to_string());
        out.push("    }".to_string());
        out.push("    acc".to_string());
        out.push("}".to_string());
        i += 1;
    }
    out.truncate(lines);
    out.join("\n")
}

fn mathml_batch_markdown() -> String {
    let formulas = [
        r"$E = mc^2$",
        r"$\int_{-\infty}^{\infty} e^{-x^2}\,dx = \sqrt{\pi}$",
        r"$\sum_{n=1}^{\infty} \frac{1}{n^2} = \frac{\pi^2}{6}$",
        r"$$\begin{pmatrix} a & b \\ c & d \end{pmatrix} \begin{pmatrix} x \\ y \end{pmatrix} = \begin{pmatrix} ax + by \\ cx + dy \end{pmatrix}$$",
        r"$$\frac{\partial u}{\partial t} = \alpha \nabla^2 u + f(x, t)$$",
    ];
    let mut out = String::new();
    for i in 0..400 {
        out.push_str(formulas[i % formulas.len()]);
        out.push_str("\n\n");
    }
    out
}

fn large_flowchart_near_limits() -> String {
    // 120 nodes (limit 128) and 237 edges (limit 256).
    let mut src = String::from("flowchart TD\n");
    for i in 0..120 {
        src.push_str(&format!("  N{i}[Node {i}]\n"));
    }
    for i in 0..119 {
        src.push_str(&format!("  N{i} --> N{}\n", i + 1));
    }
    for i in 0..118 {
        src.push_str(&format!("  N{i} --> N{}\n", i + 2));
    }
    src
}

fn large_sequence_near_limits() -> String {
    // 120 participants (limit 128) and 240 messages (limit 256).
    let mut src = String::from("sequenceDiagram\n");
    for i in 0..120 {
        src.push_str(&format!("  participant P{i}\n"));
    }
    for i in 0..240 {
        let from = i % 120;
        let to = (i + 1) % 120;
        src.push_str(&format!("  P{from}->>P{to}: msg {i}\n"));
    }
    src
}

fn large_class_near_limits() -> String {
    // 120 classes (limit 128) and 237 relationships (limit 256).
    let mut src = String::from("classDiagram\n");
    for i in 0..120 {
        src.push_str(&format!("  class C{i}\n"));
    }
    for i in 0..119 {
        src.push_str(&format!("  C{i} --> C{}\n", i + 1));
    }
    for i in 0..118 {
        src.push_str(&format!("  C{i} <|-- C{}\n", i + 2));
    }
    src
}

fn large_state_near_limits() -> String {
    // 120 named states + [*] (limit 128) and 238 transitions (limit 256).
    let mut src = String::from("stateDiagram-v2\n  [*] --> S0\n");
    for i in 0..119 {
        src.push_str(&format!("  S{i} --> S{}\n", i + 1));
    }
    for i in 0..117 {
        src.push_str(&format!("  S{i} --> S{}\n", i + 2));
    }
    src.push_str("  S119 --> [*]\n");
    src
}

fn large_er_near_limits() -> String {
    // 120 entities (limit 128) and 237 relationships (limit 256).
    let mut src = String::from("erDiagram\n");
    for i in 0..119 {
        src.push_str(&format!("  E{i} ||--o{{ E{} : link_{i}\n", i + 1));
    }
    for i in 0..118 {
        src.push_str(&format!("  E{i} }}o--|| E{} : ref_{i}\n", i + 2));
    }
    src
}

fn large_gantt_near_limits() -> String {
    // 120 tasks (limit 128) across 6 sections.
    let mut src = String::from("gantt\n  title Large Release Schedule\n  dateFormat YYYY-MM-DD\n");
    for i in 0..120 {
        if i % 20 == 0 {
            src.push_str(&format!("  section Phase {}\n", i / 20 + 1));
        }
        if i == 0 {
            src.push_str("  Task 0 :t0, 2026-01-01, 2d\n");
        } else {
            src.push_str(&format!("  Task {i} :t{i}, after t{}, 2d\n", i - 1));
        }
    }
    src
}

#[test]
fn html_export_10k_mixed_document_and_fragment_within_budget() {
    let source = mixed_document(10_000);
    let options = ExportOptions::default();

    assert_stage_budget("html_render_document_10k_mixed", || {
        let html = render_document(&source, "Mixed 10k").expect("mixed document export");
        assert!(html.contains("<span class=\"hl-"));
        assert!(html.contains("<math"));
        assert!(html.contains("<table>"));
        assert!(html.contains("<ul>"));
    });

    assert_stage_budget("html_render_fragment_10k_mixed", || {
        let fragment = render_fragment(&source, &options).expect("mixed fragment export");
        assert!(!fragment.headings.is_empty());
        assert!(fragment.html.contains("<span class=\"hl-"));
        assert!(fragment.html.contains("<table>"));
        assert!(fragment.html.contains("<ul>"));
    });
}

#[test]
fn html_export_10k_code_heavy_document_and_fragment_within_budget() {
    let source = code_heavy_document(10_000);
    let options = ExportOptions::default();

    assert_stage_budget("html_render_document_10k_code_heavy", || {
        let html = render_document(&source, "Code Heavy 10k").expect("code-heavy document export");
        assert!(html.contains("<span class=\"hl-keyword\">"));
    });

    assert_stage_budget("html_render_fragment_10k_code_heavy", || {
        let fragment = render_fragment(&source, &options).expect("code-heavy fragment export");
        assert!(fragment.html.contains("<span class=\"hl-keyword\">"));
    });
}

#[test]
fn html_export_10k_math_heavy_document_and_fragment_within_budget() {
    let source = math_heavy_document(10_000);
    let options = ExportOptions::default();

    assert_stage_budget("html_render_document_10k_math_heavy", || {
        let html = render_document(&source, "Math Heavy 10k").expect("math-heavy document export");
        assert!(html.contains("<math"));
    });

    assert_stage_budget("html_render_fragment_10k_math_heavy", || {
        let fragment = render_fragment(&source, &options).expect("math-heavy fragment export");
        assert!(fragment.html.contains("<math"));
    });
}

#[test]
fn html_export_20_mermaid_diagrams_document_and_fragment_within_budget() {
    let source = twenty_mermaid_diagrams_document();
    let options = ExportOptions::default();

    assert_stage_budget("html_render_document_20_mermaid", || {
        let html = render_document(&source, "Mermaid 20").expect("mermaid document export");
        assert_eq!(html.matches("class=\"mermaid-diagram\"").count(), 20);
    });

    assert_stage_budget("html_render_fragment_20_mermaid", || {
        let fragment = render_fragment(&source, &options).expect("mermaid fragment export");
        assert_eq!(
            fragment.html.matches("class=\"mermaid-diagram\"").count(),
            20
        );
    });
}

#[test]
fn highlight_100_blocks_across_11_languages_utf8_and_utf16_within_budget() {
    let blocks = highlight_100_blocks();

    assert_stage_budget("highlight_100_blocks_11_langs_utf8", || {
        let mut total_spans = 0usize;
        for (lang, code) in &blocks {
            let spans = highlight_bytes_checked(lang, code).expect("utf-8 highlight");
            total_spans += spans.len();
        }
        assert!(total_spans > 500);
    });

    assert_stage_budget("highlight_100_blocks_11_langs_utf16", || {
        let mut total_spans = 0usize;
        for (lang, code) in &blocks {
            let spans = highlight_checked(lang, code).expect("utf-16 highlight");
            total_spans += spans.len();
        }
        assert!(total_spans > 500);
    });
}

#[test]
fn highlight_rust_1k_to_4k_lines_scales_linearly() {
    let small = rust_source_lines(1_000);
    let large = rust_source_lines(4_000);

    let t_small = assert_stage_budget("highlight_rust_1k_lines", || {
        let spans = highlight_bytes_checked("rust", &small).expect("1k rust highlight");
        assert!(!spans.is_empty());
    });

    let t_large = assert_stage_budget("highlight_rust_4k_lines", || {
        let spans = highlight_bytes_checked("rust", &large).expect("4k rust highlight");
        assert!(!spans.is_empty());
    });

    let ratio = t_large / t_small.max(0.0001);
    let ceiling = if cfg!(debug_assertions) {
        baselines().scaling_ratio_debug_max
    } else {
        baselines().scaling_ratio_release_max
    };
    println!(
        "[export-perf] highlight_rust_1k_to_4k_scaling: {ratio:.2}x ({t_small:.3}ms -> {t_large:.3}ms, ceiling: {ceiling:.1}x)"
    );
    assert!(
        ratio < ceiling,
        "4x Rust highlight input cost {ratio:.2}x time ({t_small:.3}ms -> {t_large:.3}ms), exceeding {ceiling:.1}x"
    );
}

#[test]
fn mathml_pulldown_latex_batch_within_budget() {
    let source = mathml_batch_markdown();
    let options = ExportOptions::default();

    assert_stage_budget("mathml_pulldown_latex_batch", || {
        let fragment = render_fragment(&source, &options).expect("mathml batch");
        assert!(fragment.html.matches("<math").count() >= 400);
    });
}

#[test]
fn mermaid_all_six_diagram_kinds_near_limits_within_budget() {
    let cases: &[(&str, DiagramKind, String)] = &[
        (
            "mermaid_flowchart_near_limits",
            DiagramKind::Flowchart,
            large_flowchart_near_limits(),
        ),
        (
            "mermaid_sequence_near_limits",
            DiagramKind::Sequence,
            large_sequence_near_limits(),
        ),
        (
            "mermaid_class_near_limits",
            DiagramKind::Class,
            large_class_near_limits(),
        ),
        (
            "mermaid_state_near_limits",
            DiagramKind::State,
            large_state_near_limits(),
        ),
        (
            "mermaid_er_near_limits",
            DiagramKind::Er,
            large_er_near_limits(),
        ),
        (
            "mermaid_gantt_near_limits",
            DiagramKind::Gantt,
            large_gantt_near_limits(),
        ),
    ];

    for (name, expected_kind, source) in cases {
        assert_stage_budget(name, || {
            let (kind, svg) =
                render_mermaid_svg(source).unwrap_or_else(|err| panic!("{name} failed: {err}"));
            assert_eq!(kind, *expected_kind);
            assert!(svg.starts_with("<svg "));
        });
    }
}

/// The [`Timing`] reported when the warm-up and then each timed run take exactly
/// `delays` milliseconds, on a clock that only `body` moves.
fn timing_of(delays: &[u64]) -> Timing {
    let clock = Cell::new(Duration::ZERO);
    let mut remaining = delays.iter();
    let timing = time_millis_by(
        || clock.get(),
        delays.len() - 1,
        || {
            let delay = remaining.next().expect("more runs than delays");
            clock.set(clock.get() + Duration::from_millis(*delay));
        },
    );
    assert_eq!(remaining.next(), None, "fewer runs than delays");
    timing
}

/// Contention only ever makes a sample slower, so the fastest of N is the
/// closest estimate of what the code costs, and the worst shows how much the
/// machine interfered. Both must survive the summary: one fast sample among
/// slow ones, and a warm-up faster than any sample that must not count.
#[test]
fn timing_reports_the_fastest_and_worst_samples() {
    let timing = timing_of(&[0, 40, 2, 41]);
    assert_eq!(timing.fastest, 2.0, "not the fastest sample: {timing:?}");
    assert_eq!(timing.worst, 41.0, "worst sample lost: {timing:?}");
}

#[test]
fn timing_computes_median_and_p95_across_seven_samples() {
    // Warm-up (0ms) + 7 timed samples: sorted [2, 5, 8, 12, 16, 20, 45].
    assert_eq!(
        timing_of(&[0, 45, 2, 16, 8, 20, 5, 12]),
        Timing {
            fastest: 2.0,
            median: 12.0,
            p95: 45.0,
            worst: 45.0,
        }
    );
}

/// Seven samples cannot tell p95 from the worst sample, nor show the even-count
/// median; twenty separate both.
#[test]
fn timing_separates_p95_from_the_worst_of_twenty_samples() {
    // Warm-up (0ms) + 20 timed samples of 20, 19, … 1 ms.
    let delays: Vec<u64> = std::iter::once(0).chain((1..=20).rev()).collect();
    assert_eq!(
        timing_of(&delays),
        Timing {
            fastest: 1.0,
            median: 10.5,
            p95: 19.0,
            worst: 20.0,
        }
    );
}

/// A clock that stood still, or a figure in seconds, would pass every budget.
/// A busy machine only lengthens a sleep, so this lower bound cannot flake.
#[test]
fn timing_reads_the_real_clock_in_milliseconds() {
    let timing = time_millis(1, || std::thread::sleep(Duration::from_millis(5)));
    assert!(timing.fastest > 1.0, "a 5ms sleep measured {timing:?}");
}
