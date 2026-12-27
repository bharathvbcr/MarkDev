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
//!
//! With `MARKDEV_PERF_RECORD_DIR` set, a Release run records what each stage
//! measured, and any budget it broke, instead of failing on it.
//! `tools/perf/export_gate.py` then judges the records against the previous
//! commit on the same machine (`just test-core-perf`).

use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use markdev::highlight::{highlight_bytes_checked, highlight_checked};
use markdev::html::mermaid::{render_mermaid_svg, DiagramKind};
use markdev::html::{render_document, render_fragment, ExportOptions};
use serde::Deserialize;
use serde_json::{json, Value};

mod timing;

use timing::{
    assert_scales_linearly, replay, undisturbed, Body, Run, Spread, Timing, Turn, TAIL_SAMPLES,
};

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

impl BenchmarkBudget {
    /// Why `timing` breaks the shipping budget, if it does.
    fn release_breach(&self, timing: &Timing) -> Option<String> {
        self.release_breaches(timing)
            .into_iter()
            .next()
            .map(|(_, why)| why)
    }

    /// Every shipping limit that `timing` breaks, by the name the records use.
    ///
    /// The CPU median catches a stage that works longer, and the CPU p95 one
    /// that sometimes does. Neither sees a stage that waits, so the fastest run
    /// on the wall clock is held to the median budget as well: a wait in every
    /// run lengthens that one too, while a busy machine rarely disturbs them
    /// all. A p95 of fewer than [`TAIL_SAMPLES`] samples is only the worst one,
    /// so it is refused, and nothing else is judged.
    fn release_breaches(&self, timing: &Timing) -> Vec<(&'static str, String)> {
        let (median_max, p95_max) = (self.release_budget_ms, self.release_p95_budget_ms);
        if timing.samples < TAIL_SAMPLES {
            return vec![("samples", format!("p95 needs {TAIL_SAMPLES} samples"))];
        }
        let median = (timing.cpu.median >= median_max).then(|| {
            let why = format!("CPU median over the median budget of {median_max:.1}ms");
            ("cpu_median", why)
        });
        let every_run = (timing.wall.fastest >= median_max).then(|| {
            let why = format!("every run over the median budget of {median_max:.1}ms");
            ("wall_fastest", why)
        });
        let p95 = (timing.cpu.p95 >= p95_max).then(|| {
            let why = format!("CPU p95 over the p95 budget of {p95_max:.1}ms");
            ("cpu_p95", why)
        });
        [median, every_run, p95].into_iter().flatten().collect()
    }

    /// Debug runs each stage once, against a ceiling for pathological cost.
    fn debug_breach(&self, timing: &Timing) -> Option<String> {
        let max = self.debug_budget_ms;
        (timing.wall.median >= max)
            .then(|| format!("wall median over its debug budget of {max:.1}ms"))
    }
}

/// How often a stage of 10ms or more is timed: the fewest runs with a p95, and
/// once in Debug, where only pathological cost is judged.
const SLOW_STAGE_RUNS: usize = if cfg!(debug_assertions) {
    1
} else {
    TAIL_SAMPLES
};

/// Quicker stages can afford more, and two disturbed runs instead of one.
const QUICK_STAGE_RUNS: usize = if cfg!(debug_assertions) {
    1
} else {
    2 * TAIL_SAMPLES
};

/// What one Release stage measured, as `tools/perf/export_gate.py` reads it.
fn stage_record(stage: &str, commit: &str, budget: &BenchmarkBudget, timing: &Timing) -> Value {
    let spread = |s: Spread| json!({"fastest": s.fastest, "median": s.median, "p95": s.p95, "worst": s.worst});
    let breaches: Vec<Value> = budget
        .release_breaches(timing)
        .into_iter()
        .map(|(limit, why)| json!({"limit": limit, "why": why}))
        .collect();
    json!({
        "stage": stage,
        "commit": commit,
        "samples": timing.samples,
        "wall": spread(timing.wall),
        "cpu": spread(timing.cpu),
        "limits": {
            "median_ms": budget.release_budget_ms,
            "p95_ms": budget.release_p95_budget_ms,
        },
        "breaches": breaches,
    })
}

/// Where this run records its stages instead of judging them, if asked to. A
/// Debug run judges its own ceiling and records nothing.
fn record_dir() -> Option<PathBuf> {
    std::env::var_os("MARKDEV_PERF_RECORD_DIR")
        .filter(|dir| !dir.is_empty() && !cfg!(debug_assertions))
        .map(PathBuf::from)
}

/// Writes `record` as `<dir>/<stage>.json`, never over an earlier one.
fn write_record(dir: &Path, stage: &str, record: &Value) {
    let path = dir.join(format!("{stage}.json"));
    fs::create_dir_all(dir)
        .and_then(|()| fs::File::create_new(&path))
        .and_then(|mut file| writeln!(file, "{record:#}"))
        .unwrap_or_else(|error| panic!("could not record {}: {error}", path.display()));
}

/// Times `stages` in alternation and holds each to its budget, or records them
/// for `tools/perf/export_gate.py` to judge.
fn assert_stage_budgets<const N: usize>(
    turn: &Turn,
    rounds: usize,
    stages: [(&str, Body<'_>); N],
) -> [Timing; N] {
    let names = stages.each_ref().map(|(name, _)| *name);
    let timings = turn.time_millis(rounds, stages.map(|(_, body)| body));
    let records = record_dir().map(|dir| {
        let commit = std::env::var("MARKDEV_PERF_COMMIT")
            .expect("MARKDEV_PERF_RECORD_DIR needs MARKDEV_PERF_COMMIT");
        (dir, commit)
    });
    let mut breaches = Vec::new();
    for (name, timing) in names.iter().zip(&timings) {
        let budget = baselines()
            .benchmarks
            .get(*name)
            .unwrap_or_else(|| panic!("missing baseline entry {name:?} in perf_baselines.json"));
        let (breach, limits) = if cfg!(debug_assertions) {
            let max = budget.debug_budget_ms;
            (
                budget.debug_breach(timing),
                format!("debug ceiling: {max:.1}ms"),
            )
        } else {
            let (median, p95) = (budget.release_budget_ms, budget.release_p95_budget_ms);
            let limits = format!("median ceiling: {median:.1}ms, p95 ceiling: {p95:.1}ms");
            (budget.release_breach(timing), limits)
        };
        let baseline = budget.baseline_ms;
        println!("[export-perf] {name}: {timing} (baseline: {baseline:.3}ms, {limits})");
        let breach = breach.map(|why| format!("{name}: {why} ({timing})"));
        match &records {
            Some((dir, commit)) => {
                write_record(dir, name, &stage_record(name, commit, budget, timing));
                if let Some(breach) = breach {
                    println!("[export-perf] recorded for the judge: {breach}");
                }
            }
            None => breaches.extend(breach),
        }
    }
    assert!(breaches.is_empty(), "{}", breaches.join("\n"));
    timings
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
    let turn = Turn::take();
    let source = mixed_document(10_000);
    let options = ExportOptions::default();

    assert_stage_budgets(
        &turn,
        SLOW_STAGE_RUNS,
        [
            (
                "html_render_document_10k_mixed",
                Box::new(|| {
                    let html =
                        render_document(&source, "Mixed 10k").expect("mixed document export");
                    assert!(html.contains("<span class=\"hl-"));
                    assert!(html.contains("<math"));
                    assert!(html.contains("<table>"));
                    assert!(html.contains("<ul>"));
                }),
            ),
            (
                "html_render_fragment_10k_mixed",
                Box::new(|| {
                    let fragment =
                        render_fragment(&source, &options).expect("mixed fragment export");
                    assert!(!fragment.headings.is_empty());
                    assert!(fragment.html.contains("<span class=\"hl-"));
                    assert!(fragment.html.contains("<table>"));
                    assert!(fragment.html.contains("<ul>"));
                }),
            ),
        ],
    );
}

#[test]
fn html_export_10k_code_heavy_document_and_fragment_within_budget() {
    let turn = Turn::take();
    let source = code_heavy_document(10_000);
    let options = ExportOptions::default();

    assert_stage_budgets(
        &turn,
        SLOW_STAGE_RUNS,
        [
            (
                "html_render_document_10k_code_heavy",
                Box::new(|| {
                    let html = render_document(&source, "Code Heavy 10k")
                        .expect("code-heavy document export");
                    assert!(html.contains("<span class=\"hl-keyword\">"));
                }),
            ),
            (
                "html_render_fragment_10k_code_heavy",
                Box::new(|| {
                    let fragment =
                        render_fragment(&source, &options).expect("code-heavy fragment export");
                    assert!(fragment.html.contains("<span class=\"hl-keyword\">"));
                }),
            ),
        ],
    );
}

#[test]
fn html_export_10k_math_heavy_document_and_fragment_within_budget() {
    let turn = Turn::take();
    let source = math_heavy_document(10_000);
    let options = ExportOptions::default();

    assert_stage_budgets(
        &turn,
        SLOW_STAGE_RUNS,
        [
            (
                "html_render_document_10k_math_heavy",
                Box::new(|| {
                    let html = render_document(&source, "Math Heavy 10k")
                        .expect("math-heavy document export");
                    assert!(html.contains("<math"));
                }),
            ),
            (
                "html_render_fragment_10k_math_heavy",
                Box::new(|| {
                    let fragment =
                        render_fragment(&source, &options).expect("math-heavy fragment export");
                    assert!(fragment.html.contains("<math"));
                }),
            ),
        ],
    );
}

#[test]
fn html_export_20_mermaid_diagrams_document_and_fragment_within_budget() {
    let turn = Turn::take();
    let source = twenty_mermaid_diagrams_document();
    let options = ExportOptions::default();

    assert_stage_budgets(
        &turn,
        QUICK_STAGE_RUNS,
        [
            (
                "html_render_document_20_mermaid",
                Box::new(|| {
                    let html =
                        render_document(&source, "Mermaid 20").expect("mermaid document export");
                    assert_eq!(html.matches("class=\"mermaid-diagram\"").count(), 20);
                }),
            ),
            (
                "html_render_fragment_20_mermaid",
                Box::new(|| {
                    let fragment =
                        render_fragment(&source, &options).expect("mermaid fragment export");
                    assert_eq!(
                        fragment.html.matches("class=\"mermaid-diagram\"").count(),
                        20
                    );
                }),
            ),
        ],
    );
}

#[test]
fn highlight_100_blocks_across_11_languages_utf8_and_utf16_within_budget() {
    let turn = Turn::take();
    let blocks = highlight_100_blocks();

    assert_stage_budgets(
        &turn,
        QUICK_STAGE_RUNS,
        [
            (
                "highlight_100_blocks_11_langs_utf8",
                Box::new(|| {
                    let mut total_spans = 0usize;
                    for (lang, code) in &blocks {
                        let spans = highlight_bytes_checked(lang, code).expect("utf-8 highlight");
                        total_spans += spans.len();
                    }
                    assert!(total_spans > 500);
                }),
            ),
            (
                "highlight_100_blocks_11_langs_utf16",
                Box::new(|| {
                    let mut total_spans = 0usize;
                    for (lang, code) in &blocks {
                        let spans = highlight_checked(lang, code).expect("utf-16 highlight");
                        total_spans += spans.len();
                    }
                    assert!(total_spans > 500);
                }),
            ),
        ],
    );
}

#[test]
fn highlight_rust_1k_to_4k_lines_scales_linearly() {
    let turn = Turn::take();
    let small = rust_source_lines(1_000);
    let large = rust_source_lines(4_000);

    let timings = assert_stage_budgets(
        &turn,
        // Debug judges the ratio too, and one run of each size is too few.
        SLOW_STAGE_RUNS.max(3),
        [
            ("highlight_rust_1k_lines", &small),
            ("highlight_rust_4k_lines", &large),
        ]
        .map(|(name, source)| {
            let highlight = move || {
                let spans = highlight_bytes_checked("rust", source).expect("rust highlight");
                assert!(!spans.is_empty());
            };
            (name, Box::new(highlight) as Body<'_>)
        }),
    );

    let ceiling = if cfg!(debug_assertions) {
        baselines().scaling_ratio_debug_max
    } else {
        baselines().scaling_ratio_release_max
    };
    assert_scales_linearly("[export-perf] highlight_rust_1k_to_4k", timings, ceiling);
}

#[test]
fn mathml_pulldown_latex_batch_within_budget() {
    let turn = Turn::take();
    let source = mathml_batch_markdown();
    let options = ExportOptions::default();

    assert_stage_budgets(
        &turn,
        QUICK_STAGE_RUNS,
        [(
            "mathml_pulldown_latex_batch",
            Box::new(|| {
                let fragment = render_fragment(&source, &options).expect("mathml batch");
                assert!(fragment.html.matches("<math").count() >= 400);
            }),
        )],
    );
}

#[test]
fn mermaid_all_six_diagram_kinds_near_limits_within_budget() {
    let turn = Turn::take();
    let cases: [(&str, DiagramKind, String); 6] = [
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

    let stages = cases.each_ref().map(|(name, expected_kind, source)| {
        let render = move || {
            let (kind, svg) =
                render_mermaid_svg(source).unwrap_or_else(|err| panic!("{name} failed: {err}"));
            assert_eq!(kind, *expected_kind);
            assert!(svg.starts_with("<svg "));
        };
        (*name, Box::new(render) as Body<'_>)
    });
    assert_stage_budgets(&turn, QUICK_STAGE_RUNS, stages);
}

fn budget(name: &str) -> &'static BenchmarkBudget {
    &baselines().benchmarks[name]
}

fn breach_by(budget: &BenchmarkBudget, runs: Vec<Run>) -> String {
    let [timing] = replay([runs]);
    budget.release_breach(&timing).unwrap_or_default()
}

/// The shape CI logs: `mermaid_sequence` usually takes 3.62ms on the Intel
/// runner, and its worst logged sample took 20.48ms against a 7.5ms p95 budget.
/// Here the CPU clock charges the stall to the stage, as it does when the host
/// of a virtual machine takes the processor away.
#[test]
fn one_stall_of_any_length_does_not_break_a_budget() {
    let budget = budget("mermaid_sequence_near_limits");
    for n in TAIL_SAMPLES..=100 {
        for stall in [20.48, 10_000.0] {
            let mut runs = vec![undisturbed(3.62); n];
            runs[n / 2] = undisturbed(stall);
            assert_eq!(breach_by(budget, runs), "", "{stall}ms, {n} runs");
        }
    }
}

/// The math-heavy stage on a Mac with four times more work than cores: 27ms of
/// work, 78ms for the fastest run and 146ms for the median one, against budgets
/// of 85ms and 106ms. The stage was not slow.
#[test]
fn being_suspended_in_every_run_does_not_break_a_budget() {
    let budget = budget("html_render_document_10k_math_heavy");
    let runs = (0..TAIL_SAMPLES).map(|i| Run {
        cpu: 27.0,
        held_up: 51.0 + 7.0 * i as f64,
    });
    let [timing] = replay([runs.collect()]);
    assert!(timing.wall.median > budget.release_budget_ms, "{timing}");
    assert!(timing.wall.p95 > budget.release_p95_budget_ms, "{timing}");
    assert_eq!(budget.release_breach(&timing), None);
}

/// Seven samples were judged by their worst, so one stall decided them.
#[test]
fn too_few_samples_for_a_tail_are_refused() {
    let budget = budget("mermaid_sequence_near_limits");
    let breach = breach_by(budget, vec![undisturbed(3.62); TAIL_SAMPLES - 1]);
    assert_eq!(breach, "p95 needs 20 samples");
}

/// A stage that is slow one call in ten breaks its p95 budget at every sample
/// count and wherever the slow calls fall, with its median still healthy.
#[test]
fn a_slow_tail_breaks_the_p95_budget() {
    let budget = budget("mermaid_sequence_near_limits");
    for n in TAIL_SAMPLES..=100 {
        for phase in 0..10 {
            let slow = |i| i % 10 == phase;
            let cost = |i| {
                if slow(i) {
                    budget.release_p95_budget_ms
                } else {
                    3.62
                }
            };
            let runs = (0..n).map(|i| undisturbed(cost(i))).collect();
            let breach = breach_by(budget, runs);
            assert!(breach.starts_with("CPU p95 over"), "{breach:?}, {n} runs");
        }
    }
}

/// Whether the stage works for longer or waits for longer.
#[test]
fn a_uniform_slowdown_breaks_every_median_budget() {
    for (name, budget) in &baselines().benchmarks {
        let every_run = |held_up: f64| {
            let cpu = budget.baseline_ms;
            breach_by(budget, vec![Run { cpu, held_up }; TAIL_SAMPLES])
        };
        assert_eq!(every_run(0.0), "", "{name} at its baseline");
        for ms in [budget.release_budget_ms, 2.0 * budget.release_budget_ms] {
            let working = breach_by(budget, vec![undisturbed(ms); TAIL_SAMPLES]);
            let waiting = every_run(ms);
            assert!(
                working.starts_with("CPU median over"),
                "{name}: {working:?}"
            );
            assert!(waiting.starts_with("every run over"), "{name}: {waiting:?}");
        }
    }
}

/// CI job 160902677570 broke the p95 budget of UTF-8 highlighting alone. Another
/// run may break the median budget as well, and the judge must still see the p95.
#[test]
fn a_record_names_every_limit_that_broke() {
    let name = "highlight_100_blocks_11_langs_utf8";
    let budget = budget(name);
    let mut runs = vec![undisturbed(18.0); TAIL_SAMPLES];
    runs[..2].fill(undisturbed(49.766));
    let [timing] = replay([runs]);
    let record = stage_record(name, "abc", budget, &timing);
    let limits: Vec<&str> = record["breaches"]
        .as_array()
        .expect("breaches is a list")
        .iter()
        .filter_map(|breach| breach["limit"].as_str())
        .collect();
    assert_eq!(limits, ["cpu_median", "wall_fastest", "cpu_p95"]);
    assert_eq!(
        budget.release_breach(&timing).as_deref(),
        record["breaches"][0]["why"].as_str(),
    );
    assert_eq!(
        (&record["stage"], &record["commit"], &record["cpu"]["p95"]),
        (&json!(name), &json!("abc"), &json!(timing.cpu.p95)),
    );
}
