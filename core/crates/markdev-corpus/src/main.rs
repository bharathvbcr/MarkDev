//! Cross-repository Markdown corpus runner (`markdev-corpus`).
//!
//! Walks one or more repository roots, parses and renders every `.md` file in
//! both `SyntaxExtensions::obsidian_vault()` and `SyntaxExtensions::strict_gfm()`
//! modes, checks fenced code block syntax-highlighting coverage, emits a
//! structured JSON report, and optionally compares counts and latencies against
//! a tracked baseline JSON file.
//!
//! Counts only say something about MarkDev when both scans read the same
//! documents, so each root is compared on its own and only when its content
//! hash matches the baseline's. A root whose documents changed is reported as
//! not compared, which fails the check without blaming the parser: record a new
//! baseline by running the scan with `--output` on the baseline's path.

use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Instant;

use markdev_highlight::highlight_bytes_checked;
use markdev_html::mermaid::{render_mermaid_svg, MermaidError};
use markdev_html::{render_fragment, DialectPolicy, ExportOptions, FileAccess};
use markdev_md::{
    options_for, parse_checked_with_extensions, BlockKind, SpanKind, SyntaxExtensions,
};
use pulldown_cmark::{CodeBlockKind, Event, Parser, Tag, TagEnd};
use serde::{Deserialize, Serialize};

const SKIPPED_DIRS: &[&str] = &[
    ".git",
    "target",
    "node_modules",
    "build",
    ".build",
    "DerivedData",
    ".obsidian",
];

#[derive(Debug, Clone)]
struct RootSpec {
    name: String,
    path: PathBuf,
}

#[derive(Debug, Clone)]
struct Config {
    roots: Vec<RootSpec>,
    output: Option<PathBuf>,
    baseline: Option<PathBuf>,
    max_latency_ratio: f64,
    fail_on_errors: bool,
    fail_on_mermaid_fallbacks: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct CorpusReport {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    baseline_comparison: Option<BaselineComparison>,
    roots: Vec<RootSummary>,
    summary: CorpusSummary,
    slowest_files: Vec<FileTiming>,
    errors: Vec<FileError>,
    #[serde(default)]
    mermaid_failures: Vec<MermaidFailure>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct RootSummary {
    name: String,
    files: usize,
    bytes: usize,
    lines: usize,
    /// Hash of every scanned path and its text. Absent from older baselines.
    #[serde(default)]
    content_hash: Option<String>,
    /// This root's share of each count in `GATED_COUNTS`.
    #[serde(default)]
    counts: BTreeMap<String, usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
struct BaselineComparison {
    /// The same documents gave a worse result: MarkDev changed.
    regressions: Vec<String>,
    /// What could not be judged, and why. Never a pass.
    not_compared: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CountRule {
    /// A fault count: a rise is a regression and a fall is a fix.
    NoIncrease,
    /// Recognised syntax: the same text must give the same count, because
    /// losing real tags is as wrong as inventing them.
    Unchanged,
}

struct GatedCount {
    label: &'static str,
    rule: CountRule,
    read: fn(&CorpusSummary) -> usize,
}

const fn gated(
    label: &'static str,
    rule: CountRule,
    read: fn(&CorpusSummary) -> usize,
) -> GatedCount {
    GatedCount { label, rule, read }
}

const UNHIGHLIGHTED: &str = "code_blocks.unhighlighted";

const GATED_COUNTS: &[GatedCount] = &[
    gated("obsidian.parse_errors", CountRule::NoIncrease, |s| {
        s.obsidian.parse_errors
    }),
    gated("obsidian.html_errors", CountRule::NoIncrease, |s| {
        s.obsidian.html_errors
    }),
    gated("obsidian.inline_math_spans", CountRule::Unchanged, |s| {
        s.obsidian.inline_math_spans
    }),
    gated("obsidian.display_math_blocks", CountRule::Unchanged, |s| {
        s.obsidian.display_math_blocks
    }),
    gated("obsidian.tag_spans", CountRule::Unchanged, |s| {
        s.obsidian.tag_spans
    }),
    gated("strict_gfm.parse_errors", CountRule::NoIncrease, |s| {
        s.strict_gfm.parse_errors
    }),
    gated("strict_gfm.html_errors", CountRule::NoIncrease, |s| {
        s.strict_gfm.html_errors
    }),
    gated("strict_gfm.inline_math_spans", CountRule::Unchanged, |s| {
        s.strict_gfm.inline_math_spans
    }),
    gated(
        "strict_gfm.display_math_blocks",
        CountRule::Unchanged,
        |s| s.strict_gfm.display_math_blocks,
    ),
    gated("strict_gfm.tag_spans", CountRule::Unchanged, |s| {
        s.strict_gfm.tag_spans
    }),
    gated(UNHIGHLIGHTED, CountRule::NoIncrease, |s| {
        s.code_blocks.unhighlighted
    }),
    gated("mermaid.fallback_banners", CountRule::NoIncrease, |s| {
        s.mermaid.fallback_banners
    }),
    gated("mermaid.unsupported_diagrams", CountRule::NoIncrease, |s| {
        s.mermaid.unsupported_diagrams
    }),
];

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct CorpusSummary {
    files_scanned: usize,
    total_bytes: usize,
    total_lines: usize,
    fallback_syntect_enabled: bool,
    obsidian: ModeMetrics,
    strict_gfm: ModeMetrics,
    code_blocks: CodeBlockMetrics,
    #[serde(default)]
    mermaid: MermaidMetrics,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct ModeMetrics {
    parse_errors: usize,
    html_errors: usize,
    inline_math_spans: usize,
    display_math_blocks: usize,
    tag_spans: usize,
    total_parse_ms: f64,
    p95_parse_ms: f64,
    max_parse_ms: f64,
    total_html_ms: f64,
    p95_html_ms: f64,
    max_html_ms: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct CodeBlockMetrics {
    total_fenced_non_text: usize,
    highlighted: usize,
    unhighlighted: usize,
    unhighlighted_by_language: BTreeMap<String, usize>,
    by_language: BTreeMap<String, LanguageStats>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct LanguageStats {
    total: usize,
    highlighted: usize,
    unhighlighted: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct MermaidMetrics {
    total_blocks: usize,
    rendered_svgs: usize,
    unsupported_diagrams: usize,
    fallback_banners: usize,
    rendered_by_kind: BTreeMap<String, usize>,
    fallbacks_by_error: BTreeMap<String, usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
struct MermaidFailure {
    root: String,
    path: String,
    line: usize,
    category: String,
    error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct FileTiming {
    root: String,
    path: String,
    bytes: usize,
    obsidian_parse_ms: f64,
    obsidian_html_ms: f64,
    strict_gfm_parse_ms: f64,
    strict_gfm_html_ms: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct FileError {
    root: String,
    path: String,
    mode: String,
    stage: String,
    error: String,
}

fn main() -> ExitCode {
    let config = match parse_args(env::args().skip(1)) {
        Ok(cfg) => cfg,
        Err(msg) => {
            eprintln!("{msg}");
            return ExitCode::from(2);
        }
    };

    let mut report = match run_corpus(&config.roots) {
        Ok(report) => report,
        Err(err) => {
            eprintln!("corpus scan failed: {err}");
            return ExitCode::from(1);
        }
    };

    let mut failed = false;

    if let Some(baseline_path) = &config.baseline {
        match load_baseline(baseline_path) {
            Ok(baseline) => {
                let comparison =
                    compare_against_baseline(&report, &baseline, config.max_latency_ratio);
                failed |= print_comparison(&comparison);
                report.baseline_comparison = Some(comparison);
            }
            Err(err) => {
                eprintln!("baseline check failed: {err}");
                failed = true;
            }
        }
    }

    let json = match serde_json::to_string_pretty(&report) {
        Ok(json) => json,
        Err(err) => {
            eprintln!("failed to serialize corpus report: {err}");
            return ExitCode::from(1);
        }
    };

    if let Some(output_path) = &config.output {
        if let Some(parent) = output_path.parent() {
            if !parent.as_os_str().is_empty() {
                if let Err(err) = fs::create_dir_all(parent) {
                    eprintln!("failed to create output directory: {err}");
                    return ExitCode::from(1);
                }
            }
        }
        if let Err(err) = fs::write(output_path, format!("{json}\n")) {
            eprintln!("failed to write {}: {err}", output_path.display());
            return ExitCode::from(1);
        }
    } else {
        println!("{json}");
    }

    if config.fail_on_errors && !report.errors.is_empty() {
        eprintln!(
            "corpus scan recorded {} parse/HTML errors",
            report.errors.len()
        );
        failed = true;
    }

    if config.fail_on_mermaid_fallbacks && !report.mermaid_failures.is_empty() {
        eprintln!(
            "corpus scan recorded {} Mermaid fallback banner(s):",
            report.mermaid_failures.len()
        );
        for failure in &report.mermaid_failures {
            eprintln!(
                "  - {}/{}:{} [{}]: {}",
                failure.root, failure.path, failure.line, failure.category, failure.error
            );
        }
        failed = true;
    }

    if failed {
        ExitCode::from(1)
    } else {
        ExitCode::SUCCESS
    }
}

fn load_baseline(path: &Path) -> Result<CorpusReport, String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    serde_json::from_str(&raw).map_err(|e| format!("parse {}: {e}", path.display()))
}

/// Prints each outcome under its own heading and returns whether any failed.
fn print_comparison(comparison: &BaselineComparison) -> bool {
    for (heading, lines) in [
        (
            "MarkDev reads the same documents differently than the baseline:",
            &comparison.regressions,
        ),
        (
            "not compared, so not a MarkDev regression; record a new baseline if the change is meant:",
            &comparison.not_compared,
        ),
    ] {
        if !lines.is_empty() {
            eprintln!("{heading}");
            for line in lines {
                eprintln!("  - {line}");
            }
        }
    }
    *comparison != BaselineComparison::default()
}

fn parse_args<I: IntoIterator<Item = String>>(args: I) -> Result<Config, String> {
    let mut roots = Vec::new();
    let mut output = None;
    let mut baseline = None;
    let mut max_latency_ratio = 2.5f64;
    let mut fail_on_errors = false;
    let mut fail_on_mermaid_fallbacks = false;

    let mut iter = args.into_iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--root" => {
                let value = iter
                    .next()
                    .ok_or("--root requires <name>=<path> or <path>")?;
                roots.push(parse_root_spec(&value)?);
            }
            "--output" => {
                let value = iter.next().ok_or("--output requires a file path")?;
                output = Some(PathBuf::from(value));
            }
            "--baseline" => {
                let value = iter.next().ok_or("--baseline requires a file path")?;
                baseline = Some(PathBuf::from(value));
            }
            "--max-latency-ratio" => {
                let value = iter
                    .next()
                    .ok_or("--max-latency-ratio requires a floating-point number")?;
                max_latency_ratio = value
                    .parse::<f64>()
                    .map_err(|_| format!("invalid --max-latency-ratio: {value}"))?;
            }
            "--fail-on-errors" => {
                fail_on_errors = true;
            }
            "--fail-on-mermaid-fallbacks" => {
                fail_on_mermaid_fallbacks = true;
            }
            "--help" | "-h" => {
                return Err(usage().to_string());
            }
            other if other.starts_with('-') => {
                return Err(format!("unknown flag: {other}\n\n{}", usage()));
            }
            positional => {
                roots.push(parse_root_spec(positional)?);
            }
        }
    }

    if roots.is_empty() {
        return Err(format!("at least one root is required\n\n{}", usage()));
    }
    // Roots are matched to the baseline by name, so a repeated one would be
    // judged against the wrong documents.
    let mut names = BTreeSet::new();
    if let Some(root) = roots.iter().find(|r| !names.insert(r.name.as_str())) {
        return Err(format!("duplicate root name: {}", root.name));
    }

    Ok(Config {
        roots,
        output,
        baseline,
        max_latency_ratio,
        fail_on_errors,
        fail_on_mermaid_fallbacks,
    })
}

fn usage() -> &'static str {
    "Usage: markdev-corpus [--root <name>=<path> | <path>]... [--output <json>] [--baseline <json>] [--max-latency-ratio <float>] [--fail-on-errors] [--fail-on-mermaid-fallbacks]"
}

fn parse_root_spec(raw: &str) -> Result<RootSpec, String> {
    if let Some((name, path)) = raw.split_once('=') {
        if name.is_empty() || path.is_empty() {
            return Err(format!("invalid --root specification: {raw}"));
        }
        Ok(RootSpec {
            name: name.to_string(),
            path: PathBuf::from(path),
        })
    } else {
        let path = PathBuf::from(raw);
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("corpus")
            .to_string();
        Ok(RootSpec { name, path })
    }
}

fn collect_markdown_files(root: &Path, out: &mut Vec<PathBuf>) -> Result<(), String> {
    if !root.exists() {
        return Err(format!("root does not exist: {}", root.display()));
    }
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let entries = fs::read_dir(&dir).map_err(|e| format!("read_dir {}: {e}", dir.display()))?;
        let mut children: Vec<PathBuf> = Vec::new();
        for entry in entries {
            let entry = entry.map_err(|e| format!("dir entry in {}: {e}", dir.display()))?;
            let path = entry.path();
            let file_type = entry
                .file_type()
                .map_err(|e| format!("file_type {}: {e}", path.display()))?;
            if file_type.is_symlink() {
                continue;
            }
            if file_type.is_dir() {
                let name = entry.file_name();
                if name.to_str().is_some_and(|n| SKIPPED_DIRS.contains(&n)) {
                    continue;
                }
                children.push(path);
            } else if file_type.is_file()
                && path
                    .extension()
                    .and_then(|ext| ext.to_str())
                    .is_some_and(|ext| ext.eq_ignore_ascii_case("md"))
            {
                out.push(path);
            }
        }
        children.sort();
        stack.extend(children.into_iter().rev());
    }
    out.sort();
    Ok(())
}

fn run_corpus(roots: &[RootSpec]) -> Result<CorpusReport, String> {
    // Warm up one-time grammar / syntax-set initialization so the first file
    // with a fenced code block does not skew per-file latency measurements.
    let _ = highlight_bytes_checked("rust", "fn main() {}");
    #[cfg(feature = "fallback-syntect")]
    {
        let _ = highlight_bytes_checked("sql", "SELECT 1;");
    }

    let mut report = CorpusReport::default();
    report.summary.fallback_syntect_enabled = cfg!(feature = "fallback-syntect");

    let mut obs_parse_latencies: Vec<f64> = Vec::new();
    let mut obs_html_latencies: Vec<f64> = Vec::new();
    let mut gfm_parse_latencies: Vec<f64> = Vec::new();
    let mut gfm_html_latencies: Vec<f64> = Vec::new();
    let mut file_timings: Vec<FileTiming> = Vec::new();

    for root in roots {
        let mut files = Vec::new();
        collect_markdown_files(&root.path, &mut files)?;

        let mut root_summary = RootSummary {
            name: root.name.clone(),
            ..Default::default()
        };
        let mut content_hash = ContentHash::new();
        let before = count_values(&report.summary);

        for file in files {
            let rel = file
                .strip_prefix(&root.path)
                .unwrap_or(&file)
                .display()
                .to_string();
            let content =
                fs::read_to_string(&file).map_err(|e| format!("read {}: {e}", file.display()))?;
            let bytes = content.len();
            let lines = content.lines().count();

            content_hash.field(rel.as_bytes());
            content_hash.field(content.as_bytes());

            root_summary.files += 1;
            root_summary.bytes += bytes;
            root_summary.lines += lines;
            report.summary.files_scanned += 1;
            report.summary.total_bytes += bytes;
            report.summary.total_lines += lines;

            // 1. Obsidian vault mode
            let obs_ext = SyntaxExtensions::obsidian_vault();
            let t0 = Instant::now();
            let obs_parse = parse_checked_with_extensions(&content, obs_ext);
            let obs_parse_ms = elapsed_ms(t0);
            obs_parse_latencies.push(obs_parse_ms);
            report.summary.obsidian.total_parse_ms += obs_parse_ms;
            match obs_parse {
                Ok(parsed) => {
                    report.summary.obsidian.inline_math_spans += parsed
                        .spans
                        .iter()
                        .filter(|s| s.kind == SpanKind::InlineMath as u16)
                        .count();
                    report.summary.obsidian.display_math_blocks += parsed
                        .blocks
                        .iter()
                        .filter(|b| b.kind == BlockKind::MathBlock as u16)
                        .count();
                    report.summary.obsidian.tag_spans += parsed
                        .spans
                        .iter()
                        .filter(|s| s.kind == SpanKind::Tag as u16)
                        .count();
                }
                Err(err) => {
                    report.summary.obsidian.parse_errors += 1;
                    report.errors.push(FileError {
                        root: root.name.clone(),
                        path: rel.clone(),
                        mode: "obsidian_vault".to_string(),
                        stage: "parse".to_string(),
                        error: format!("{err:?}"),
                    });
                }
            }

            let t1 = Instant::now();
            let obs_html = render_fragment(
                &content,
                &ExportOptions {
                    file_access: FileAccess::None,
                    dialect_policy: DialectPolicy::Explicit(obs_ext),
                    ..Default::default()
                },
            );
            let obs_html_ms = elapsed_ms(t1);
            obs_html_latencies.push(obs_html_ms);
            report.summary.obsidian.total_html_ms += obs_html_ms;
            if let Err(err) = obs_html {
                report.summary.obsidian.html_errors += 1;
                report.errors.push(FileError {
                    root: root.name.clone(),
                    path: rel.clone(),
                    mode: "obsidian_vault".to_string(),
                    stage: "html".to_string(),
                    error: format!("{err:?}"),
                });
            }

            // 2. Strict GFM mode
            let gfm_ext = SyntaxExtensions::strict_gfm();
            let t2 = Instant::now();
            let gfm_parse = parse_checked_with_extensions(&content, gfm_ext);
            let gfm_parse_ms = elapsed_ms(t2);
            gfm_parse_latencies.push(gfm_parse_ms);
            report.summary.strict_gfm.total_parse_ms += gfm_parse_ms;
            match gfm_parse {
                Ok(parsed) => {
                    report.summary.strict_gfm.inline_math_spans += parsed
                        .spans
                        .iter()
                        .filter(|s| s.kind == SpanKind::InlineMath as u16)
                        .count();
                    report.summary.strict_gfm.display_math_blocks += parsed
                        .blocks
                        .iter()
                        .filter(|b| b.kind == BlockKind::MathBlock as u16)
                        .count();
                    report.summary.strict_gfm.tag_spans += parsed
                        .spans
                        .iter()
                        .filter(|s| s.kind == SpanKind::Tag as u16)
                        .count();
                }
                Err(err) => {
                    report.summary.strict_gfm.parse_errors += 1;
                    report.errors.push(FileError {
                        root: root.name.clone(),
                        path: rel.clone(),
                        mode: "strict_gfm".to_string(),
                        stage: "parse".to_string(),
                        error: format!("{err:?}"),
                    });
                }
            }

            let t3 = Instant::now();
            let gfm_html = render_fragment(
                &content,
                &ExportOptions {
                    file_access: FileAccess::None,
                    dialect_policy: DialectPolicy::Explicit(gfm_ext),
                    ..Default::default()
                },
            );
            let gfm_html_ms = elapsed_ms(t3);
            gfm_html_latencies.push(gfm_html_ms);
            report.summary.strict_gfm.total_html_ms += gfm_html_ms;
            if let Err(err) = gfm_html {
                report.summary.strict_gfm.html_errors += 1;
                report.errors.push(FileError {
                    root: root.name.clone(),
                    path: rel.clone(),
                    mode: "strict_gfm".to_string(),
                    stage: "html".to_string(),
                    error: format!("{err:?}"),
                });
            }

            // 3. Fenced code block highlight coverage and Mermaid diagram audit
            audit_code_blocks(
                &content,
                &root.name,
                &rel,
                &mut report.summary.code_blocks,
                &mut report.summary.mermaid,
                &mut report.mermaid_failures,
            );

            file_timings.push(FileTiming {
                root: root.name.clone(),
                path: rel,
                bytes,
                obsidian_parse_ms: round2(obs_parse_ms),
                obsidian_html_ms: round2(obs_html_ms),
                strict_gfm_parse_ms: round2(gfm_parse_ms),
                strict_gfm_html_ms: round2(gfm_html_ms),
            });
        }

        root_summary.content_hash = Some(content_hash.finish());
        root_summary.counts = count_values(&report.summary)
            .into_iter()
            .zip(before)
            .map(|((label, after), (_, before))| (label.to_string(), after - before))
            .collect();
        report.roots.push(root_summary);
    }

    finalize_latencies(
        &mut report.summary.obsidian,
        &mut obs_parse_latencies,
        &mut obs_html_latencies,
    );
    finalize_latencies(
        &mut report.summary.strict_gfm,
        &mut gfm_parse_latencies,
        &mut gfm_html_latencies,
    );

    file_timings.sort_by(|a, b| {
        b.obsidian_html_ms
            .total_cmp(&a.obsidian_html_ms)
            .then_with(|| a.path.cmp(&b.path))
    });
    file_timings.truncate(5);
    report.slowest_files = file_timings;

    Ok(report)
}

fn count_values(summary: &CorpusSummary) -> Vec<(&'static str, usize)> {
    GATED_COUNTS
        .iter()
        .map(|count| (count.label, (count.read)(summary)))
        .collect()
}

/// 64-bit FNV-1a over length-prefixed fields. It has to give the same answer on
/// every platform and toolchain, which the standard library's hasher does not
/// promise; it tells corpora apart and is not a security measure.
struct ContentHash(u64);

impl ContentHash {
    fn new() -> Self {
        Self(0xcbf2_9ce4_8422_2325)
    }

    fn field(&mut self, bytes: &[u8]) {
        for byte in (bytes.len() as u64).to_le_bytes().iter().chain(bytes) {
            self.0 = (self.0 ^ u64::from(*byte)).wrapping_mul(0x0000_0100_0000_01b3);
        }
    }

    fn finish(self) -> String {
        format!("{:016x}", self.0)
    }
}

fn mermaid_error_category(err: &MermaidError) -> &'static str {
    match err {
        MermaidError::InputTooLarge { .. } => "input_too_large",
        MermaidError::UnsupportedDirective(_) => "unsupported_directive",
        MermaidError::UnsupportedDiagram(_) => "unsupported_diagram",
        MermaidError::Parse(_) => "parse",
        MermaidError::BudgetExceeded(_) => "budget_exceeded",
        MermaidError::SanitizationRejected => "sanitization_rejected",
    }
}

fn line_number_at_offset(source: &str, byte_offset: usize) -> usize {
    let clamped = byte_offset.min(source.len());
    1 + source[..clamped].bytes().filter(|&b| b == b'\n').count()
}

fn audit_code_blocks(
    source: &str,
    root_name: &str,
    rel_path: &str,
    metrics: &mut CodeBlockMetrics,
    mermaid_metrics: &mut MermaidMetrics,
    mermaid_failures: &mut Vec<MermaidFailure>,
) {
    enum ActiveFence {
        Highlight(String),
        Mermaid { start_line: usize },
    }

    let mut active: Option<ActiveFence> = None;
    let mut current_code = String::new();

    for (event, range) in
        Parser::new_ext(source, options_for(SyntaxExtensions::strict_gfm())).into_offset_iter()
    {
        match event {
            Event::Start(Tag::CodeBlock(CodeBlockKind::Fenced(info))) => {
                current_code.clear();
                let is_mermaid = info
                    .split_whitespace()
                    .next()
                    .is_some_and(|token| token.eq_ignore_ascii_case("mermaid"));
                if is_mermaid {
                    active = Some(ActiveFence::Mermaid {
                        start_line: line_number_at_offset(source, range.start),
                    });
                } else {
                    let token = info
                        .trim()
                        .split([' ', '\t', ','])
                        .next()
                        .unwrap_or("")
                        .to_ascii_lowercase();
                    if !token.is_empty()
                        && !matches!(token.as_str(), "text" | "txt" | "plaintext" | "math")
                    {
                        active = Some(ActiveFence::Highlight(token));
                    } else {
                        active = None;
                    }
                }
            }
            Event::Text(text) if active.is_some() => {
                current_code.push_str(&text);
            }
            Event::End(TagEnd::CodeBlock) => match active.take() {
                Some(ActiveFence::Highlight(lang)) => {
                    if current_code.trim().is_empty() {
                        continue;
                    }
                    metrics.total_fenced_non_text += 1;
                    let entry = metrics.by_language.entry(lang.clone()).or_default();
                    entry.total += 1;
                    let highlighted = highlight_bytes_checked(&lang, &current_code)
                        .map(|spans| !spans.is_empty())
                        .unwrap_or(false);
                    if highlighted {
                        metrics.highlighted += 1;
                        entry.highlighted += 1;
                    } else {
                        metrics.unhighlighted += 1;
                        entry.unhighlighted += 1;
                        *metrics.unhighlighted_by_language.entry(lang).or_insert(0) += 1;
                    }
                }
                Some(ActiveFence::Mermaid { start_line }) => {
                    mermaid_metrics.total_blocks += 1;
                    match render_mermaid_svg(&current_code) {
                        Ok((kind, _)) => {
                            mermaid_metrics.rendered_svgs += 1;
                            *mermaid_metrics
                                .rendered_by_kind
                                .entry(kind.as_str().to_string())
                                .or_insert(0) += 1;
                        }
                        Err(MermaidError::UnsupportedDiagram(_)) => {
                            mermaid_metrics.unsupported_diagrams += 1;
                        }
                        Err(err) => {
                            let category = mermaid_error_category(&err).to_string();
                            mermaid_metrics.fallback_banners += 1;
                            *mermaid_metrics
                                .fallbacks_by_error
                                .entry(category.clone())
                                .or_insert(0) += 1;
                            mermaid_failures.push(MermaidFailure {
                                root: root_name.to_string(),
                                path: rel_path.to_string(),
                                line: start_line,
                                category,
                                error: err.to_string(),
                            });
                        }
                    }
                }
                None => {}
            },
            _ => {}
        }
    }
}

fn finalize_latencies(
    metrics: &mut ModeMetrics,
    parse_latencies: &mut [f64],
    html_latencies: &mut [f64],
) {
    metrics.total_parse_ms = round2(metrics.total_parse_ms);
    metrics.total_html_ms = round2(metrics.total_html_ms);
    let (p95_p, max_p) = percentiles(parse_latencies);
    let (p95_h, max_h) = percentiles(html_latencies);
    metrics.p95_parse_ms = round2(p95_p);
    metrics.max_parse_ms = round2(max_p);
    metrics.p95_html_ms = round2(p95_h);
    metrics.max_html_ms = round2(max_h);
}

fn percentiles(values: &mut [f64]) -> (f64, f64) {
    if values.is_empty() {
        return (0.0, 0.0);
    }
    values.sort_by(f64::total_cmp);
    let max = *values.last().unwrap_or(&0.0);
    let idx = ((values.len() as f64) * 0.95).ceil() as usize;
    let p95 = values[idx.saturating_sub(1).min(values.len() - 1)];
    (p95, max)
}

fn elapsed_ms(start: Instant) -> f64 {
    start.elapsed().as_secs_f64() * 1000.0
}

fn round2(value: f64) -> f64 {
    (value * 100.0).round() / 100.0
}

fn compare_against_baseline(
    actual: &CorpusReport,
    baseline: &CorpusReport,
    max_latency_ratio: f64,
) -> BaselineComparison {
    let mut regressions = Vec::new();
    let mut not_compared = Vec::new();
    let a = &actual.summary;
    let b = &baseline.summary;
    // A build without syntect highlights fewer languages, whatever the parser does.
    let same_highlighter = a.fallback_syntect_enabled == b.fallback_syntect_enabled;

    for base in &baseline.roots {
        if !actual.roots.iter().any(|root| root.name == base.name) {
            not_compared.push(format!("{}: in the baseline but not scanned", base.name));
        }
    }
    for root in &actual.roots {
        match baseline.roots.iter().find(|base| base.name == root.name) {
            None => not_compared.push(format!("{}: not in the baseline", root.name)),
            Some(base) if base.content_hash.is_none() => {
                not_compared.push(format!("{}: the baseline has no content hash", root.name));
            }
            Some(base) if base.content_hash != root.content_hash => not_compared.push(format!(
                "{}: its documents changed ({} files, {} bytes; baseline {} files, {} bytes)",
                root.name, root.files, root.bytes, base.files, base.bytes
            )),
            Some(base) => {
                compare_root(
                    root,
                    base,
                    same_highlighter,
                    &mut regressions,
                    &mut not_compared,
                );
            }
        }
    }
    if !same_highlighter {
        not_compared.push(format!(
            "{UNHIGHLIGHTED}: fallback-syntect is {} here and {} in the baseline",
            a.fallback_syntect_enabled, b.fallback_syntect_enabled
        ));
    }

    // The totals cover every root, so they compare only when every root did.
    if max_latency_ratio > 0.0 && !not_compared.is_empty() {
        not_compared.push("latency: the two scans did not do the same work".to_string());
    } else if max_latency_ratio > 0.0 {
        for (label, cur, base) in [
            (
                "obsidian.total_parse_ms",
                a.obsidian.total_parse_ms,
                b.obsidian.total_parse_ms,
            ),
            (
                "obsidian.total_html_ms",
                a.obsidian.total_html_ms,
                b.obsidian.total_html_ms,
            ),
            (
                "strict_gfm.total_parse_ms",
                a.strict_gfm.total_parse_ms,
                b.strict_gfm.total_parse_ms,
            ),
            (
                "strict_gfm.total_html_ms",
                a.strict_gfm.total_html_ms,
                b.strict_gfm.total_html_ms,
            ),
        ] {
            if base > 0.0 {
                let budget = base * max_latency_ratio + 50.0;
                if cur > budget {
                    regressions.push(format!(
                        "{label} regressed: {cur:.2}ms > budget {budget:.2}ms (baseline {base:.2}ms × {max_latency_ratio})"
                    ));
                }
            }
        }
    }

    BaselineComparison {
        regressions,
        not_compared,
    }
}

/// Compares two scans of the same documents.
fn compare_root(
    root: &RootSummary,
    base: &RootSummary,
    same_highlighter: bool,
    regressions: &mut Vec<String>,
    not_compared: &mut Vec<String>,
) {
    for GatedCount { label, rule, .. } in GATED_COUNTS {
        if *label == UNHIGHLIGHTED && !same_highlighter {
            continue;
        }
        let (Some(&now), Some(&then)) = (root.counts.get(*label), base.counts.get(*label)) else {
            not_compared.push(format!("{}: the baseline has no {label}", root.name));
            continue;
        };
        let regressed = match rule {
            CountRule::NoIncrease => now > then,
            CountRule::Unchanged => now != then,
        };
        if regressed {
            let change = if now > then { "increased" } else { "decreased" };
            regressions.push(format!(
                "{}: {label} {change}: {now}, baseline {then}",
                root.name
            ));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            static COUNTER: AtomicU64 = AtomicU64::new(0);
            let n = COUNTER.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir()
                .join(format!("markdev-corpus-{label}-{}-{n}", std::process::id()));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn corpus_runner_scans_markdown_and_reports_metrics() {
        let dir = TempDir::new("scan");
        fs::write(
            dir.0.join("sample.md"),
            "# Hello\n\nUse $x + 1$ and #valid-tag and #5847/ and [#a169b67](https://example.com).\n\n```toml\nname = \"markdev\"\n```\n",
        )
        .unwrap();
        fs::create_dir_all(dir.0.join("target")).unwrap();
        fs::write(dir.0.join("target/ignored.md"), "# Ignored\n").unwrap();

        let report = run_corpus(&[RootSpec {
            name: "sample".into(),
            path: dir.0.clone(),
        }])
        .unwrap();

        assert_eq!(report.summary.files_scanned, 1);
        assert_eq!(report.summary.obsidian.parse_errors, 0);
        assert_eq!(report.summary.obsidian.html_errors, 0);
        assert_eq!(report.summary.strict_gfm.inline_math_spans, 0);
        assert_eq!(report.summary.obsidian.inline_math_spans, 1);
        assert_eq!(report.summary.obsidian.tag_spans, 1);
        assert_eq!(report.summary.code_blocks.total_fenced_non_text, 1);
        assert_eq!(report.summary.code_blocks.highlighted, 1);
        assert_eq!(report.summary.code_blocks.unhighlighted, 0);
    }

    fn scan(roots: &[(&str, &TempDir)]) -> CorpusReport {
        let specs: Vec<RootSpec> = roots
            .iter()
            .map(|(name, dir)| RootSpec {
                name: name.to_string(),
                path: dir.0.clone(),
            })
            .collect();
        let mut report = run_corpus(&specs).unwrap();
        // The clock decides these; the tests that judge latency set them.
        for mode in [&mut report.summary.obsidian, &mut report.summary.strict_gfm] {
            mode.total_parse_ms = 0.0;
            mode.total_html_ms = 0.0;
        }
        report
    }

    fn vault(label: &str) -> TempDir {
        let dir = TempDir::new(label);
        fs::write(
            dir.0.join("note.md"),
            "# Note\n\nUse $x + 1$ and #first-tag and #second-tag.\n",
        )
        .unwrap();
        dir
    }

    #[test]
    fn an_unchanged_scan_passes() {
        let dir = vault("unchanged");
        let baseline = scan(&[("docs", &dir)]);
        assert_eq!(baseline.roots[0].counts["obsidian.tag_spans"], 2);
        assert_eq!(baseline.roots[0].counts["obsidian.inline_math_spans"], 1);

        let comparison = compare_against_baseline(&scan(&[("docs", &dir)]), &baseline, 2.0);
        assert_eq!(comparison, BaselineComparison::default());
        assert!(!print_comparison(&comparison));
    }

    #[test]
    fn baseline_comparison_detects_count_and_latency_regressions() {
        let dir = vault("regressions");
        let mut baseline = scan(&[("docs", &dir)]);
        baseline.summary.obsidian.total_parse_ms = 100.0;
        let mut actual = baseline.clone();
        actual.roots[0]
            .counts
            .insert("strict_gfm.inline_math_spans".into(), 1);
        actual.summary.obsidian.total_parse_ms = 400.0;

        let comparison = compare_against_baseline(&actual, &baseline, 2.0);
        assert_eq!(comparison.regressions.len(), 2, "{comparison:?}");
        assert_eq!(comparison.not_compared, Vec::<String>::new());
        assert!(print_comparison(&comparison));
    }

    /// Losing a real tag used to pass, because only a rise was checked.
    #[test]
    fn the_same_documents_must_give_the_same_syntax_counts() {
        let dir = vault("exact");
        let baseline = scan(&[("docs", &dir)]);
        for (tags, change) in [(1, "decreased: 1"), (3, "increased: 3")] {
            let mut actual = baseline.clone();
            actual.roots[0]
                .counts
                .insert("obsidian.tag_spans".into(), tags);
            let comparison = compare_against_baseline(&actual, &baseline, 2.0);
            assert_eq!(
                comparison.regressions,
                [format!("docs: obsidian.tag_spans {change}, baseline 2")]
            );
            assert_eq!(comparison.not_compared, Vec::<String>::new());
        }
    }

    #[test]
    fn fewer_faults_are_not_a_regression() {
        let dir = vault("faults");
        let actual = scan(&[("docs", &dir)]);
        let mut baseline = actual.clone();
        for label in ["mermaid.fallback_banners", UNHIGHLIGHTED] {
            baseline.roots[0].counts.insert(label.into(), 5);
        }
        assert_eq!(
            compare_against_baseline(&actual, &baseline, 2.0),
            BaselineComparison::default()
        );
    }

    /// The scheduled scan failed every day this way: MarkDev's own notes gained
    /// tags, and the check blamed the parser.
    #[test]
    fn edited_documents_are_reported_as_changed_and_not_as_a_regression() {
        let dir = vault("edited");
        let baseline = scan(&[("docs", &dir)]);
        fs::write(dir.0.join("starter.md"), "A #new-tag and $y$.\n").unwrap();

        let comparison = compare_against_baseline(&scan(&[("docs", &dir)]), &baseline, 2.0);
        assert_eq!(comparison.regressions, Vec::<String>::new());
        assert_eq!(comparison.not_compared.len(), 2, "{comparison:?}");
        assert!(comparison.not_compared[0].starts_with("docs: its documents changed (2 files"));
        assert!(comparison.not_compared[1].starts_with("latency: "));
        assert!(print_comparison(&comparison), "not compared is not a pass");
    }

    #[test]
    fn a_changed_root_does_not_hide_a_regression_in_another() {
        let (changed, steady) = (vault("changed"), vault("steady"));
        let mut baseline = scan(&[("changed", &changed), ("steady", &steady)]);
        baseline.roots[1]
            .counts
            .insert("obsidian.tag_spans".into(), 7);
        fs::write(changed.0.join("more.md"), "#more\n").unwrap();

        let actual = scan(&[("changed", &changed), ("steady", &steady)]);
        let comparison = compare_against_baseline(&actual, &baseline, 0.0);
        assert_eq!(
            comparison.regressions,
            ["steady: obsidian.tag_spans decreased: 2, baseline 7"]
        );
        assert_eq!(comparison.not_compared.len(), 1, "{comparison:?}");
    }

    #[test]
    fn whatever_cannot_be_compared_is_named() {
        let dir = vault("coverage");
        let actual = scan(&[("docs", &dir)]);
        let not_compared = |baseline: &CorpusReport| {
            let comparison = compare_against_baseline(&actual, baseline, 0.0);
            assert_eq!(comparison.regressions, Vec::<String>::new());
            comparison.not_compared
        };

        let mut renamed = actual.clone();
        renamed.roots[0].name = "old".into();
        assert_eq!(
            not_compared(&renamed),
            [
                "old: in the baseline but not scanned",
                "docs: not in the baseline"
            ]
        );

        let mut no_hash = actual.clone();
        no_hash.roots[0].content_hash = None;
        assert_eq!(
            not_compared(&no_hash),
            ["docs: the baseline has no content hash"]
        );

        let mut no_count = actual.clone();
        no_count.roots[0].counts.remove("obsidian.tag_spans");
        assert_eq!(
            not_compared(&no_count),
            ["docs: the baseline has no obsidian.tag_spans"]
        );

        let mut other_build = actual.clone();
        other_build.summary.fallback_syntect_enabled ^= true;
        other_build.roots[0].counts.insert(UNHIGHLIGHTED.into(), 9);
        assert_eq!(not_compared(&other_build).len(), 1);
    }

    #[test]
    fn the_content_hash_covers_names_text_and_where_each_ends() {
        let hash = |fields: &[&str]| {
            let mut hash = ContentHash::new();
            for field in fields {
                hash.field(field.as_bytes());
            }
            hash.finish()
        };
        assert_eq!(hash(&[]), "cbf29ce484222325");
        assert_ne!(hash(&["ab", "c"]), hash(&["a", "bc"]));

        let dir = vault("hash");
        let before = scan(&[("docs", &dir)]);
        fs::rename(dir.0.join("note.md"), dir.0.join("renamed.md")).unwrap();
        let after = scan(&[("docs", &dir)]);
        assert_ne!(before.roots[0].content_hash, after.roots[0].content_hash);
    }

    /// Adding a root to the workflow or a count to the gate needs a new baseline.
    #[test]
    fn the_tracked_baseline_covers_every_root_and_count_the_workflow_scans() {
        let baseline: CorpusReport =
            serde_json::from_str(include_str!("../../../../tools/corpus/baseline.json")).unwrap();
        let workflow = include_str!("../../../../.github/workflows/corpus.yml");
        let scanned: Vec<&str> = workflow
            .lines()
            .filter_map(|line| line.trim().strip_prefix("--root ")?.split_once('='))
            .map(|(name, _)| name)
            .collect();
        let recorded: Vec<&str> = baseline.roots.iter().map(|r| r.name.as_str()).collect();
        assert!(!scanned.is_empty());
        assert_eq!(recorded, scanned);

        assert!(baseline.summary.fallback_syntect_enabled);
        assert!(workflow.contains("--features fallback-syntect"));
        for root in &baseline.roots {
            assert!(root.content_hash.is_some(), "{}", root.name);
            for count in GATED_COUNTS {
                assert!(
                    root.counts.contains_key(count.label),
                    "{} {}",
                    root.name,
                    count.label
                );
            }
        }
    }

    #[test]
    fn mermaid_audit_tracks_rendered_unsupported_and_fallback_blocks() {
        let dir = TempDir::new("mermaid");
        fs::write(
            dir.0.join("diagrams.md"),
            concat!(
                "# Diagrams\n\n",
                "```mermaid\n",
                "flowchart TD\n",
                "  A[Start] --> B[End]\n",
                "```\n\n",
                "```mermaid\n",
                "sequenceDiagram\n",
                "  Alice->>Bob: Hello\n",
                "```\n\n",
                "```mermaid\n",
                "pie\n",
                "  \"Cats\" : 40\n",
                "  \"Dogs\" : 60\n",
                "```\n\n",
                "```mermaid\n",
                "flowchart TD\n",
                "  A[Unclosed\n",
                "```\n\n",
                "```mermaid\n",
                "flowchart TD\n",
                "  A --> B\n",
                "  click A \"javascript:alert(1)\"\n",
                "```\n",
            ),
        )
        .unwrap();

        let report = run_corpus(&[RootSpec {
            name: "docs".into(),
            path: dir.0.clone(),
        }])
        .unwrap();

        // The `click` directive no longer falls back: the integrated export
        // strips it to an inert SVG (PR #57), so that block renders. PR #71
        // was written against a tree that still refused it with
        // `unsupported_directive`.
        assert_eq!(report.summary.mermaid.total_blocks, 5);
        assert_eq!(report.summary.mermaid.rendered_svgs, 3);
        assert_eq!(report.summary.mermaid.unsupported_diagrams, 1);
        assert_eq!(report.summary.mermaid.fallback_banners, 1);
        assert_eq!(
            report.summary.mermaid.rendered_by_kind.get("flowchart"),
            Some(&2)
        );
        assert_eq!(
            report.summary.mermaid.rendered_by_kind.get("sequence"),
            Some(&1)
        );
        assert_eq!(
            report.summary.mermaid.fallbacks_by_error.get("parse"),
            Some(&1)
        );
        assert_eq!(
            report
                .summary
                .mermaid
                .fallbacks_by_error
                .get("unsupported_directive"),
            None
        );

        assert_eq!(report.mermaid_failures.len(), 1);
        assert_eq!(report.mermaid_failures[0].root, "docs");
        assert_eq!(report.mermaid_failures[0].path, "diagrams.md");
        assert_eq!(report.mermaid_failures[0].line, 19);
        assert_eq!(report.mermaid_failures[0].category, "parse");
        assert!(report.mermaid_failures[0].error.contains("syntax error"));
    }

    #[test]
    fn baseline_comparison_detects_mermaid_fallback_regression() {
        let dir = vault("fallbacks");
        let mut baseline = scan(&[("docs", &dir)]);
        let mut actual = baseline.clone();
        for (report, banners) in [(&mut baseline, 2), (&mut actual, 3)] {
            report.roots[0]
                .counts
                .insert("mermaid.fallback_banners".into(), banners);
        }

        let comparison = compare_against_baseline(&actual, &baseline, 2.5);
        assert_eq!(
            comparison.regressions,
            ["docs: mermaid.fallback_banners increased: 3, baseline 2"]
        );
    }

    #[test]
    fn parse_args_refuses_a_repeated_root_name() {
        let args = ["docs=/tmp/a", "docs=/tmp/b"].map(String::from);
        assert_eq!(parse_args(args).unwrap_err(), "duplicate root name: docs");
    }

    #[test]
    fn parse_args_supports_fail_on_mermaid_fallbacks_flag() {
        let cfg = parse_args([
            "--root".to_string(),
            "docs=/tmp/docs".to_string(),
            "--fail-on-mermaid-fallbacks".to_string(),
        ])
        .unwrap();
        assert!(cfg.fail_on_mermaid_fallbacks);
        assert!(!cfg.fail_on_errors);
    }
}
