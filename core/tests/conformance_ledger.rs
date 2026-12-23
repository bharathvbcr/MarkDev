//! Strict conformance xfail and divergence ledger enforcement.
//!
//! Reads the committed machine-readable ledgers under `contracts/conformance/`
//! and verifies every case against `markdev`:
//! - A case marked `"pass"` that fails is an unlisted failure -> test fails.
//! - A case marked `"xfail"` that passes is an unexpected pass (XPASS) -> test fails.
//! - Every Mermaid diagram kind in `mermaid_capabilities.json` must match the
//!   actual `markdev::html::mermaid::render_mermaid_svg` capability.

use std::fs;
use std::path::{Path, PathBuf};

use markdev::html::mermaid::{render_mermaid_svg, MermaidError};
use markdev::html::render_document;
use markdev::md::{
    model::{BlockKind, SpanKind},
    parse_checked,
};
use serde::Deserialize;

fn repo_root() -> PathBuf {
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    manifest
        .join("..")
        .canonicalize()
        .unwrap_or_else(|e| panic!("repository root above {}: {e}", manifest.display()))
}

fn read_json<T: for<'de> Deserialize<'de>>(rel: &str) -> T {
    let path = repo_root().join(rel);
    let raw = fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()));
    serde_json::from_str(&raw)
        .unwrap_or_else(|e| panic!("failed to parse JSON {}: {e}", path.display()))
}

#[derive(Debug, Deserialize)]
struct ConformanceLedger {
    schema_version: u32,
    cases: Vec<ConformanceCase>,
}

#[derive(Debug, Deserialize)]
struct ConformanceCase {
    id: String,
    suite: String,
    description: String,
    input: String,
    check: CaseCheck,
    status: ExpectedStatus,
    #[serde(default)]
    reason: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
enum ExpectedStatus {
    Pass,
    Xfail,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum CaseCheck {
    ParseHasBlock {
        block_kind: String,
    },
    ParseHasBlockAndRevealed {
        block_kind: String,
        revealed: String,
    },
    ParseHasSpan {
        span_kind: String,
    },
    ParseHasSpanAndRevealed {
        span_kind: String,
        revealed: String,
    },
    HtmlContains {
        substring: String,
    },
    HtmlNotContains {
        substring: String,
    },
}

#[derive(Debug, Deserialize)]
struct MermaidLedger {
    schema_version: u32,
    diagrams: Vec<MermaidDiagramEntry>,
    security_cases: Vec<MermaidSecurityCase>,
}

#[derive(Debug, Deserialize)]
struct MermaidDiagramEntry {
    kind: String,
    native_editor: SupportLevel,
    html_export: SupportLevel,
    divergence: bool,
    sample: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
enum SupportLevel {
    Supported,
    Unsupported,
}

#[derive(Debug, Deserialize)]
struct MermaidSecurityCase {
    id: String,
    input: String,
    #[serde(default)]
    expected_error: Option<String>,
    #[serde(default)]
    expected_outcome: Option<String>,
    status: ExpectedStatus,
}

fn is_inert_svg(svg: &str) -> bool {
    if !svg.starts_with("<svg ") || !svg.ends_with("</svg>") {
        return false;
    }
    let lower = svg.to_ascii_lowercase();
    let without_xmlns = lower.replace("xmlns=\"http://www.w3.org/2000/svg\"", "");
    !(lower.contains("<script")
        || lower.contains("<foreignobject")
        || lower.contains("<a ")
        || lower.contains("<a>")
        || lower.contains("href=")
        || lower.contains("onclick")
        || lower.contains("onload")
        || lower.contains("onerror")
        || lower.contains("javascript:")
        || without_xmlns.contains("http://")
        || without_xmlns.contains("https://")
        || without_xmlns.contains("url("))
}

#[derive(Debug, PartialEq, Eq)]
enum LedgerVerdict {
    Ok,
    UnlistedFailure(String),
    UnexpectedPass(String),
}

fn evaluate_expectation(
    id: &str,
    expected: ExpectedStatus,
    actual_passed: bool,
    detail: &str,
) -> LedgerVerdict {
    match (expected, actual_passed) {
        (ExpectedStatus::Pass, true) | (ExpectedStatus::Xfail, false) => LedgerVerdict::Ok,
        (ExpectedStatus::Pass, false) => LedgerVerdict::UnlistedFailure(format!(
            "unlisted conformance failure for `{id}`: {detail}"
        )),
        (ExpectedStatus::Xfail, true) => LedgerVerdict::UnexpectedPass(format!(
            "unexpected pass (XPASS) for xfail case `{id}` — promote it to `pass` in the ledger"
        )),
    }
}

fn parse_block_kind(name: &str) -> BlockKind {
    match name {
        "Heading" => BlockKind::Heading,
        "Paragraph" => BlockKind::Paragraph,
        "CodeBlock" => BlockKind::CodeBlock,
        "Table" => BlockKind::Table,
        "List" => BlockKind::List,
        "ListItem" => BlockKind::ListItem,
        "BlockQuote" => BlockKind::BlockQuote,
        "Callout" => BlockKind::Callout,
        other => panic!("unknown BlockKind in conformance ledger: {other:?}"),
    }
}

fn parse_span_kind(name: &str) -> SpanKind {
    match name {
        "Strong" => SpanKind::Strong,
        "Emphasis" => SpanKind::Emphasis,
        "InlineCode" => SpanKind::InlineCode,
        "WikiLink" => SpanKind::WikiLink,
        "Highlight" => SpanKind::Highlight,
        "Tag" => SpanKind::Tag,
        "Link" => SpanKind::Link,
        "Strikethrough" => SpanKind::Strikethrough,
        other => panic!("unknown SpanKind in conformance ledger: {other:?}"),
    }
}

fn revealed_text(source: &str) -> Result<String, String> {
    let result = parse_checked(source).map_err(|e| format!("parse_checked failed: {e:?}"))?;
    let units: Vec<u16> = source.encode_utf16().collect();
    let mut hidden = vec![false; units.len()];
    for m in &result.markers {
        for slot in hidden
            .iter_mut()
            .take((m.end as usize).min(units.len()))
            .skip(m.start as usize)
        {
            *slot = true;
        }
    }
    let kept: Vec<u16> = units
        .iter()
        .zip(&hidden)
        .filter(|(_, &h)| !h)
        .map(|(&u, _)| u)
        .collect();
    Ok(String::from_utf16_lossy(&kept))
}

fn run_case(case: &ConformanceCase) -> Result<(), String> {
    match &case.check {
        CaseCheck::ParseHasBlock { block_kind } => {
            let expected = parse_block_kind(block_kind) as u16;
            let parsed = parse_checked(&case.input).map_err(|e| format!("{e:?}"))?;
            if parsed.blocks.iter().any(|b| b.kind == expected) {
                Ok(())
            } else {
                Err(format!("expected BlockKind::{block_kind} in parsed blocks"))
            }
        }
        CaseCheck::ParseHasBlockAndRevealed {
            block_kind,
            revealed,
        } => {
            let expected = parse_block_kind(block_kind) as u16;
            let parsed = parse_checked(&case.input).map_err(|e| format!("{e:?}"))?;
            if !parsed.blocks.iter().any(|b| b.kind == expected) {
                return Err(format!("expected BlockKind::{block_kind} in parsed blocks"));
            }
            let actual = revealed_text(&case.input)?;
            if actual == *revealed {
                Ok(())
            } else {
                Err(format!("expected revealed {revealed:?}, got {actual:?}"))
            }
        }
        CaseCheck::ParseHasSpan { span_kind } => {
            let expected = parse_span_kind(span_kind) as u16;
            let parsed = parse_checked(&case.input).map_err(|e| format!("{e:?}"))?;
            if parsed.spans.iter().any(|s| s.kind == expected) {
                Ok(())
            } else {
                Err(format!("expected SpanKind::{span_kind} in parsed spans"))
            }
        }
        CaseCheck::ParseHasSpanAndRevealed {
            span_kind,
            revealed,
        } => {
            let expected = parse_span_kind(span_kind) as u16;
            let parsed = parse_checked(&case.input).map_err(|e| format!("{e:?}"))?;
            if !parsed.spans.iter().any(|s| s.kind == expected) {
                return Err(format!("expected SpanKind::{span_kind} in parsed spans"));
            }
            let actual = revealed_text(&case.input)?;
            if actual == *revealed {
                Ok(())
            } else {
                Err(format!("expected revealed {revealed:?}, got {actual:?}"))
            }
        }
        CaseCheck::HtmlContains { substring } => {
            let html = render_document(&case.input, "Conformance").map_err(|e| format!("{e:?}"))?;
            if html.contains(substring.as_str()) {
                Ok(())
            } else {
                Err(format!("HTML output did not contain {substring:?}"))
            }
        }
        CaseCheck::HtmlNotContains { substring } => {
            let html = render_document(&case.input, "Conformance").map_err(|e| format!("{e:?}"))?;
            if !html.contains(substring.as_str()) {
                Ok(())
            } else {
                Err(format!("HTML output unexpectedly contained {substring:?}"))
            }
        }
    }
}

#[test]
fn commonmark_gfm_obsidian_conformance_ledger_is_strictly_enforced() {
    let ledger: ConformanceLedger = read_json("contracts/conformance/commonmark_gfm_obsidian.json");
    assert_eq!(ledger.schema_version, 1);
    assert!(!ledger.cases.is_empty());

    let mut violations = Vec::new();
    for case in &ledger.cases {
        assert!(
            matches!(case.suite.as_str(), "commonmark" | "gfm" | "obsidian"),
            "unexpected suite {:?} in {}",
            case.suite,
            case.id
        );
        assert!(
            !case.description.trim().is_empty(),
            "missing description in {}",
            case.id
        );
        if case.status == ExpectedStatus::Xfail {
            assert!(
                case.reason.as_deref().is_some_and(|r| !r.trim().is_empty()),
                "xfail case `{}` must document a non-empty reason",
                case.id
            );
        }

        let outcome = run_case(case);
        let detail = outcome.as_ref().err().cloned().unwrap_or_default();
        match evaluate_expectation(&case.id, case.status, outcome.is_ok(), &detail) {
            LedgerVerdict::Ok => {}
            LedgerVerdict::UnlistedFailure(msg) | LedgerVerdict::UnexpectedPass(msg) => {
                violations.push(msg);
            }
        }
    }

    assert!(
        violations.is_empty(),
        "conformance ledger violations:\n{}",
        violations.join("\n")
    );
}

#[test]
fn mermaid_capability_and_divergence_ledger_matches_html_renderer() {
    let ledger: MermaidLedger = read_json("contracts/conformance/mermaid_capabilities.json");
    assert_eq!(ledger.schema_version, 1);
    assert!(!ledger.diagrams.is_empty());

    for entry in &ledger.diagrams {
        let expected_divergence = entry.native_editor != entry.html_export;
        assert_eq!(
            entry.divergence, expected_divergence,
            "mermaid ledger divergence flag mismatch for `{}`",
            entry.kind
        );

        let rendered = render_mermaid_svg(&entry.sample);
        match entry.html_export {
            SupportLevel::Supported => {
                let (kind, svg) = rendered.unwrap_or_else(|e| {
                    panic!(
                        "mermaid diagram `{}` marked html_export=supported failed: {e}",
                        entry.kind
                    )
                });
                assert_eq!(kind.as_str(), entry.kind);
                assert!(
                    svg.starts_with("<svg "),
                    "mermaid diagram `{}` did not produce sanitized SVG",
                    entry.kind
                );
            }
            SupportLevel::Unsupported => {
                assert!(
                    matches!(rendered, Err(MermaidError::UnsupportedDiagram(_))),
                    "mermaid diagram `{}` marked html_export=unsupported unexpectedly returned {rendered:?}",
                    entry.kind
                );
            }
        }
    }

    let mut violations = Vec::new();
    for case in &ledger.security_cases {
        let rendered = render_mermaid_svg(&case.input);
        let (actual_passed, detail) = match (
            case.expected_outcome.as_deref(),
            case.expected_error.as_deref(),
        ) {
            (Some("SanitizedSvg"), _) => {
                let passed = matches!(rendered, Ok((_, ref svg)) if is_inert_svg(svg));
                (passed, "expected sanitized inert SVG".to_string())
            }
            (_, Some(expected_error)) => {
                let passed = matches!(
                    (rendered, expected_error),
                    (
                        Err(MermaidError::UnsupportedDirective(_)),
                        "UnsupportedDirective"
                    ) | (
                        Err(MermaidError::UnsupportedDiagram(_)),
                        "UnsupportedDiagram"
                    ) | (Err(MermaidError::Parse(_)), "Parse")
                );
                (passed, format!("expected error {expected_error}"))
            }
            (other_outcome, None) => (false, format!("unknown expected_outcome {other_outcome:?}")),
        };
        match evaluate_expectation(&case.id, case.status, actual_passed, &detail) {
            LedgerVerdict::Ok => {}
            LedgerVerdict::UnlistedFailure(msg) | LedgerVerdict::UnexpectedPass(msg) => {
                violations.push(msg);
            }
        }
    }

    assert!(
        violations.is_empty(),
        "mermaid security ledger violations:\n{}",
        violations.join("\n")
    );
}

#[test]
fn ledger_evaluator_rejects_unlisted_failures_and_unexpected_passes() {
    assert_eq!(
        evaluate_expectation("case-ok", ExpectedStatus::Pass, true, ""),
        LedgerVerdict::Ok
    );
    assert_eq!(
        evaluate_expectation("case-xfail", ExpectedStatus::Xfail, false, "expected"),
        LedgerVerdict::Ok
    );
    assert!(matches!(
        evaluate_expectation("case-regressed", ExpectedStatus::Pass, false, "boom"),
        LedgerVerdict::UnlistedFailure(_)
    ));
    assert!(matches!(
        evaluate_expectation("case-xpass", ExpectedStatus::Xfail, true, ""),
        LedgerVerdict::UnexpectedPass(_)
    ));
}
