//! Statistical Criterion benchmark suite covering all five Rust pipeline stages:
//! 1. `stage1_parse`: full `parse_checked` on the 10,000-line mixed Markdown fixture
//! 2. `stage2_incremental`: inert prose edit via `Document::replace` (`Reparse::Shifted`)
//! 3. `stage3_html`: standalone sanitized HTML document export
//! 4. `stage4_highlight`: tree-sitter syntax highlighting across core languages
//! 5. `stage5_mermaid`: pure-Rust Mermaid SVG layout and sanitization across all 6 HTML types
//!
//! Warm-up and measurement durations are bounded so CI `rust-checks` stays well
//! under its time limit while still capturing stable distributions.

use std::time::Duration;

use criterion::{black_box, criterion_group, criterion_main, Criterion};
use markdev::highlight::highlight;
use markdev::html::mermaid::render_mermaid_svg;
use markdev::html::render_document;
use markdev::md::incremental::{Document, Reparse};
use markdev::parse_checked;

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

fn prose_document(lines: usize) -> String {
    (0..lines)
        .map(|i| {
            if i % 3 == 2 {
                String::new()
            } else {
                format!("This is an ordinary sentence of prose numbered {i} with no markup in it.")
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn html_export_fixture(sections: usize) -> String {
    let mut out = String::with_capacity(sections * 512 + 1024);
    for i in 0..sections {
        out.push_str(&format!(
            "## Section {i}\n\n\
             Paragraph with **bold**, *italic*, ==highlight==, #tag{i}, and [[Note {i}]].\n\n\
             | Column A | Column B | Column C |\n\
             | --- | :---: | ---: |\n\
             | row {i} | `inline_code` | {i} |\n\n\
             > [!tip]+ Tip {i}\n\
             > Useful note body for section {i}.\n\n\
             ```rust\n\
             fn compute_{i}(n: usize) -> usize {{ n * 2 + {i} }}\n\
             ```\n\n"
        ));
    }
    out.push_str(
        "## Rich Export Constructs\n\n\
         Inline math $E = mc^2$ and $\\alpha + \\beta = \\gamma$ with a footnote reference[^bench1] \
         and a second note[^bench2].\n\n\
         $$\n\
         \\sum_{k=1}^{n} k = \\frac{n(n + 1)}{2}\n\
         $$\n\n\
         ```mermaid\n\
         flowchart TD\n\
           A[Parse] --> B{Rich?}\n\
           B -->|Yes| C[Render SVG & MathML]\n\
           B -->|No| D[Emit HTML]\n\
         ```\n\n\
         [^bench1]: Footnote verifying reference links and definition rendering during HTML export.\n\
         [^bench2]: Second footnote exercising back-reference ordering and sanitization.\n",
    );
    out
}

fn bench_stage1_parse(c: &mut Criterion) {
    let source = large_document(10_000);
    let mut group = c.benchmark_group("stage1_parse");
    group.warm_up_time(Duration::from_millis(500));
    group.measurement_time(Duration::from_secs(2));
    group.sample_size(30);

    group.bench_function("parse_10k_lines", |b| {
        b.iter(|| {
            let parsed =
                parse_checked(black_box(&source)).expect("benchmark source must parse cleanly");
            black_box(parsed.blocks.len())
        });
    });
    group.finish();
}

fn bench_stage2_incremental(c: &mut Criterion) {
    let source = prose_document(10_000);
    let anchor = source
        .find("numbered 300 ")
        .expect("prose fixture must contain anchor")
        + 5;
    let mut doc = Document::new(source);
    let mut toggle = false;

    let mut group = c.benchmark_group("stage2_incremental");
    group.warm_up_time(Duration::from_millis(500));
    group.measurement_time(Duration::from_secs(2));
    group.sample_size(30);

    group.bench_function("prose_shift_10k_lines", |b| {
        b.iter(|| {
            let replacement = if toggle { "a" } else { "b" };
            toggle = !toggle;
            let reparse = doc.replace(black_box(anchor..anchor + 1), black_box(replacement));
            assert!(
                matches!(reparse, Reparse::Shifted(_)),
                "inert prose edit must stay on Reparse::Shifted fast path"
            );
            black_box(reparse)
        });
    });
    group.finish();
}

fn bench_stage3_html(c: &mut Criterion) {
    // 46 boilerplate sections plus the rich-construct section (math, Mermaid,
    // footnotes) keeps total render work matched to the anchored 60-section
    // baseline so rolling comparisons do not trip on fixture growth.
    let source = html_export_fixture(46);
    let mut group = c.benchmark_group("stage3_html");
    group.warm_up_time(Duration::from_millis(500));
    group.measurement_time(Duration::from_secs(2));
    group.sample_size(30);

    group.bench_function("export_document", |b| {
        b.iter(|| {
            let html = render_document(black_box(&source), "Benchmark")
                .expect("HTML export fixture must render");
            black_box(html.len())
        });
    });
    group.finish();
}

fn bench_stage4_highlight(c: &mut Criterion) {
    let samples: &[(&str, &str)] = &[
        (
            "rust",
            "pub fn parse_stream(input: &str) -> Vec<usize> {\n\
                 input.lines().enumerate().filter(|(_, l)| !l.is_empty()).map(|(i, _)| i).collect()\n\
             }\n",
        ),
        (
            "swift",
            "@MainActor final class EditorBench {\n\
                 func measure(iterations: Int) -> Double { Double(iterations) * 0.5 }\n\
             }\n",
        ),
        (
            "typescript",
            "export function summarize(values: number[]): { mean: number; count: number } {\n\
                 const total = values.reduce((acc, v) => acc + v, 0);\n\
                 return { mean: total / Math.max(values.length, 1), count: values.length };\n\
             }\n",
        ),
        (
            "python",
            "def rolling_mean(xs: list[float]) -> float:\n\
                 return sum(xs) / len(xs) if xs else 0.0\n",
        ),
    ];

    let mut group = c.benchmark_group("stage4_highlight");
    group.warm_up_time(Duration::from_millis(500));
    group.measurement_time(Duration::from_secs(2));
    group.sample_size(30);

    group.bench_function("multi_language_batch", |b| {
        b.iter(|| {
            let mut total_spans = 0usize;
            for (lang, code) in samples {
                total_spans += highlight(black_box(lang), black_box(code)).len();
            }
            black_box(total_spans)
        });
    });
    group.finish();
}

fn bench_stage5_mermaid(c: &mut Criterion) {
    let diagrams: &[&str] = &[
        "flowchart TD\n  A[Start] --> B{Valid?}\n  B -->|Yes| C([Export])\n  B -->|No| D[Fallback]",
        "sequenceDiagram\n  participant Author\n  participant Core\n  Author->>Core: Parse\n  Core-->>Author: AST",
        "classDiagram\n  class Renderer {\n    +render(src)\n  }\n  class Engine\n  Renderer <|-- Engine",
        "stateDiagram-v2\n  [*] --> Parsing\n  Parsing --> Ready\n  Ready --> [*]",
        "erDiagram\n  Document ||--o{ Diagram : contains\n  Document {\n    string id PK\n  }",
        "gantt\n  title Release Plan\n  dateFormat YYYY-MM-DD\n  section Core\n  Parser :done, p1, 2026-01-01, 5d",
    ];

    let mut group = c.benchmark_group("stage5_mermaid");
    group.warm_up_time(Duration::from_millis(500));
    group.measurement_time(Duration::from_secs(2));
    group.sample_size(30);

    group.bench_function("all_six_diagram_types", |b| {
        b.iter(|| {
            let mut total_bytes = 0usize;
            for src in diagrams {
                let (_, svg) =
                    render_mermaid_svg(black_box(src)).expect("Mermaid fixture must render");
                total_bytes += svg.len();
            }
            black_box(total_bytes)
        });
    });
    group.finish();
}

criterion_group!(
    pipeline_stages,
    bench_stage1_parse,
    bench_stage2_incremental,
    bench_stage3_html,
    bench_stage4_highlight,
    bench_stage5_mermaid
);
criterion_main!(pipeline_stages);
