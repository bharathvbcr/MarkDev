//! Cross-repository Markdown corpus runner (`markdev-corpus`).
//!
//! Walks one or more repository roots, parses and renders every `.md` file in
//! both `SyntaxExtensions::obsidian_vault()` and `SyntaxExtensions::strict_gfm()`
//! modes, checks fenced code block syntax-highlighting coverage, emits a
//! structured JSON report, and optionally compares counts and latencies against
//! a tracked baseline JSON file.

use std::collections::BTreeMap;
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
}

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

    let report = match run_corpus(&config.roots) {
        Ok(report) => report,
        Err(err) => {
            eprintln!("corpus scan failed: {err}");
            return ExitCode::from(1);
        }
    };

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

    let mut failed = false;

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

    if let Some(baseline_path) = &config.baseline {
        match fs::read_to_string(baseline_path)
            .map_err(|e| format!("read {}: {e}", baseline_path.display()))
            .and_then(|raw| {
                serde_json::from_str::<CorpusReport>(&raw)
                    .map_err(|e| format!("parse {}: {e}", baseline_path.display()))
            }) {
            Ok(baseline) => {
                let regressions =
                    compare_against_baseline(&report, &baseline, config.max_latency_ratio);
                if !regressions.is_empty() {
                    eprintln!("corpus baseline regressions detected:");
                    for regression in regressions {
                        eprintln!("  - {regression}");
                    }
                    failed = true;
                }
            }
            Err(err) => {
                eprintln!("baseline check failed: {err}");
                failed = true;
            }
        }
    }

    if failed {
        ExitCode::from(1)
    } else {
        ExitCode::SUCCESS
    }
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
            files: 0,
            bytes: 0,
            lines: 0,
        };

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
) -> Vec<String> {
    let mut regressions = Vec::new();
    let a = &actual.summary;
    let b = &baseline.summary;

    if a.obsidian.parse_errors > b.obsidian.parse_errors {
        regressions.push(format!(
            "obsidian.parse_errors increased: {} > {}",
            a.obsidian.parse_errors, b.obsidian.parse_errors
        ));
    }
    if a.obsidian.html_errors > b.obsidian.html_errors {
        regressions.push(format!(
            "obsidian.html_errors increased: {} > {}",
            a.obsidian.html_errors, b.obsidian.html_errors
        ));
    }
    if a.strict_gfm.parse_errors > b.strict_gfm.parse_errors {
        regressions.push(format!(
            "strict_gfm.parse_errors increased: {} > {}",
            a.strict_gfm.parse_errors, b.strict_gfm.parse_errors
        ));
    }
    if a.strict_gfm.html_errors > b.strict_gfm.html_errors {
        regressions.push(format!(
            "strict_gfm.html_errors increased: {} > {}",
            a.strict_gfm.html_errors, b.strict_gfm.html_errors
        ));
    }
    if a.strict_gfm.inline_math_spans > b.strict_gfm.inline_math_spans {
        regressions.push(format!(
            "strict_gfm.inline_math_spans increased: {} > {}",
            a.strict_gfm.inline_math_spans, b.strict_gfm.inline_math_spans
        ));
    }
    if a.strict_gfm.display_math_blocks > b.strict_gfm.display_math_blocks {
        regressions.push(format!(
            "strict_gfm.display_math_blocks increased: {} > {}",
            a.strict_gfm.display_math_blocks, b.strict_gfm.display_math_blocks
        ));
    }
    if a.obsidian.inline_math_spans > b.obsidian.inline_math_spans {
        regressions.push(format!(
            "obsidian.inline_math_spans increased: {} > {}",
            a.obsidian.inline_math_spans, b.obsidian.inline_math_spans
        ));
    }
    if a.obsidian.tag_spans > b.obsidian.tag_spans {
        regressions.push(format!(
            "obsidian.tag_spans increased: {} > {}",
            a.obsidian.tag_spans, b.obsidian.tag_spans
        ));
    }
    if a.fallback_syntect_enabled == b.fallback_syntect_enabled
        && a.code_blocks.unhighlighted > b.code_blocks.unhighlighted
    {
        regressions.push(format!(
            "code_blocks.unhighlighted increased: {} > {} ({:?})",
            a.code_blocks.unhighlighted,
            b.code_blocks.unhighlighted,
            a.code_blocks.unhighlighted_by_language
        ));
    }
    if a.mermaid.fallback_banners > b.mermaid.fallback_banners {
        regressions.push(format!(
            "mermaid.fallback_banners increased: {} > {} ({:?})",
            a.mermaid.fallback_banners, b.mermaid.fallback_banners, a.mermaid.fallbacks_by_error
        ));
    }

    if max_latency_ratio > 0.0 {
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

    regressions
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

    #[test]
    fn baseline_comparison_detects_count_and_latency_regressions() {
        let mut baseline = CorpusReport::default();
        baseline.summary.obsidian.total_parse_ms = 100.0;
        let mut actual = baseline.clone();
        actual.summary.strict_gfm.inline_math_spans = 1;
        actual.summary.obsidian.total_parse_ms = 400.0;

        let regressions = compare_against_baseline(&actual, &baseline, 2.0);
        assert_eq!(regressions.len(), 2, "{regressions:?}");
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

        assert_eq!(report.summary.mermaid.total_blocks, 5);
        assert_eq!(report.summary.mermaid.rendered_svgs, 2);
        assert_eq!(report.summary.mermaid.unsupported_diagrams, 1);
        assert_eq!(report.summary.mermaid.fallback_banners, 2);
        assert_eq!(
            report.summary.mermaid.rendered_by_kind.get("flowchart"),
            Some(&1)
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
            Some(&1)
        );

        assert_eq!(report.mermaid_failures.len(), 2);
        assert_eq!(report.mermaid_failures[0].root, "docs");
        assert_eq!(report.mermaid_failures[0].path, "diagrams.md");
        assert_eq!(report.mermaid_failures[0].line, 19);
        assert_eq!(report.mermaid_failures[0].category, "parse");
        assert!(report.mermaid_failures[0].error.contains("syntax error"));

        assert_eq!(report.mermaid_failures[1].root, "docs");
        assert_eq!(report.mermaid_failures[1].path, "diagrams.md");
        assert_eq!(report.mermaid_failures[1].line, 24);
        assert_eq!(report.mermaid_failures[1].category, "unsupported_directive");
        assert!(report.mermaid_failures[1]
            .error
            .contains("unsupported directive"));
    }

    #[test]
    fn baseline_comparison_detects_mermaid_fallback_regression() {
        let mut baseline = CorpusReport::default();
        baseline.summary.mermaid.fallback_banners = 2;
        let mut actual = baseline.clone();
        actual.summary.mermaid.fallback_banners = 3;
        actual
            .summary
            .mermaid
            .fallbacks_by_error
            .insert("parse".into(), 3);

        let regressions = compare_against_baseline(&actual, &baseline, 2.5);
        assert_eq!(regressions.len(), 1, "{regressions:?}");
        assert!(regressions[0].contains("mermaid.fallback_banners increased: 3 > 2"));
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
