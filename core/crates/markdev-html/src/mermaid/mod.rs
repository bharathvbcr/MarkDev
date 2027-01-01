//! Pure-Rust Mermaid-to-SVG rendering pipeline.
//!
//! Supports all six diagram types — flowchart, sequence, class, state, ER, and
//! Gantt — with zero client JavaScript. Every generated SVG passes through
//! [`sanitizer::sanitize_svg`] before being embedded inside
//! `<figure class="mermaid-diagram">` alongside a `<details class="mermaid-source">`
//! disclosure holding the escaped Mermaid source.
//!
//! Parse errors, budget overflows, or sanitizer rejections degrade cleanly
//! to a styled fallback notice above the original
//! `<pre><code class="language-mermaid">` block. Inert `click` lines and
//! `%%{init:...}%%` directives are stripped during preprocessing so diagrams
//! render as sanitized static SVG without active links or remote assets.

pub mod class_diagram;
pub mod er;
pub mod flowchart;
pub mod frontend;
pub mod gantt;
pub mod ir;
mod palette_generated;
pub mod sanitizer;
pub mod sequence;
pub mod state;
pub mod svg;

use std::fmt;

// Crate-private on purpose. cbindgen emits every `pub const` in this crate
// into markdev.h as `MD<NAME>`, and these names were already taken:
// `svg::MAX_SVG_BYTES` (the 1 MB vector limit Swift reads) and
// `vault::graph::MAX_NODES`. Exported, the diagram limits replaced them in
// the header and the app's SVG cap silently fell to 256 KB.

/// Maximum raw Mermaid source bytes accepted for a single diagram.
pub(crate) const MAX_INPUT_BYTES: usize = 64 * 1024;
/// Maximum nodes / participants / entities / classes / tasks in one diagram.
pub(crate) const MAX_NODES: usize = 128;
/// Maximum edges / messages / transitions / relationships in one diagram.
pub(crate) const MAX_EDGES: usize = 256;
/// Maximum bytes of sanitized SVG output per diagram.
pub(crate) const MAX_SVG_BYTES: usize = 256 * 1024;
/// Maximum duration in days accepted for a single Gantt task.
pub(crate) const MAX_GANTT_DURATION_DAYS: i64 = 3_650;

/// Four-state visual appearance for standalone Mermaid SVG rendering, matching
/// macOS Light, Dark, High-Contrast Light, and High-Contrast Dark modes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum MermaidAppearance {
    Light = 0,
    Dark = 1,
    HighContrastLight = 2,
    HighContrastDark = 3,
}

impl MermaidAppearance {
    pub const fn all() -> [Self; 4] {
        [
            Self::Light,
            Self::Dark,
            Self::HighContrastLight,
            Self::HighContrastDark,
        ]
    }

    pub const fn from_flags(dark: bool, high_contrast: bool) -> Self {
        match (dark, high_contrast) {
            (false, false) => Self::Light,
            (true, false) => Self::Dark,
            (false, true) => Self::HighContrastLight,
            (true, true) => Self::HighContrastDark,
        }
    }

    pub const fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::Light),
            1 => Some(Self::Dark),
            2 => Some(Self::HighContrastLight),
            3 => Some(Self::HighContrastDark),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiagramKind {
    Flowchart,
    Sequence,
    Class,
    State,
    Er,
    Gantt,
}

impl DiagramKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Flowchart => "flowchart",
            Self::Sequence => "sequence",
            Self::Class => "class",
            Self::State => "state",
            Self::Er => "er",
            Self::Gantt => "gantt",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MermaidError {
    InputTooLarge { actual: usize, maximum: usize },
    UnsupportedDirective(String),
    UnsupportedDiagram(String),
    Parse(String),
    BudgetExceeded(String),
    SanitizationRejected,
}

impl fmt::Display for MermaidError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InputTooLarge { actual, maximum } => {
                write!(
                    f,
                    "diagram source is {actual} bytes (maximum {maximum} bytes)"
                )
            }
            Self::UnsupportedDirective(msg) => write!(f, "unsupported directive: {msg}"),
            Self::UnsupportedDiagram(msg) => write!(f, "unsupported diagram type: {msg}"),
            Self::Parse(msg) => write!(f, "syntax error: {msg}"),
            Self::BudgetExceeded(msg) => write!(f, "diagram exceeds size limit: {msg}"),
            Self::SanitizationRejected => {
                write!(f, "rendered SVG failed security allowlist check")
            }
        }
    }
}

/// Renders a Mermaid fenced code block to complete, sanitized HTML:
/// either `<figure class="mermaid-diagram">...` on success, or a styled
/// fallback notice above `<pre><code class="language-mermaid">...` on error.
///
/// A diagram type this renderer does not draw at all (`pie`, `mindmap`,
/// `gitGraph`, …) is not an error in the note: it stays the labelled code
/// block every Mermaid fence exported as before diagrams were drawn, rather
/// than gaining a warning banner the author can do nothing about.
pub fn render_mermaid_block(source: &str) -> String {
    let escaped_source = svg::escape_xml(source.trim_end_matches('\n'));
    match render_mermaid_svg(source) {
        Err(MermaidError::UnsupportedDiagram(_)) => {
            format!("<pre tabindex=\"0\"><code class=\"language-mermaid\">{escaped_source}</code></pre>\n")
        }
        Ok((kind, sanitized_svg)) => {
            format!(
                "<figure class=\"mermaid-diagram\" data-mermaid-kind=\"{}\">\n\
                 <div class=\"mermaid-canvas\" tabindex=\"0\">{sanitized_svg}</div>\n\
                 <details class=\"mermaid-source\">\n\
                 <summary>View Mermaid source</summary>\n\
                 <pre tabindex=\"0\"><code class=\"language-mermaid\">{escaped_source}</code></pre>\n\
                 </details>\n\
                 </figure>\n",
                kind.as_str()
            )
        }
        Err(err) => {
            let reason = svg::escape_xml(&err.to_string());
            format!(
                "<div class=\"mermaid-fallback\" role=\"note\">\n\
                 <p class=\"mermaid-error\"><strong>Mermaid diagram could not be rendered:</strong> {reason}</p>\n\
                 <pre tabindex=\"0\"><code class=\"language-mermaid\">{escaped_source}</code></pre>\n\
                 </div>\n"
            )
        }
    }
}

/// Parses, lays out, and allowlist-sanitizes a Mermaid diagram into inline SVG.
pub fn render_mermaid_svg(source: &str) -> Result<(DiagramKind, String), MermaidError> {
    if source.len() > MAX_INPUT_BYTES {
        return Err(MermaidError::InputTooLarge {
            actual: source.len(),
            maximum: MAX_INPUT_BYTES,
        });
    }

    let pre = frontend::preprocess(source)?;
    let first_line = pre
        .lines
        .first()
        .ok_or_else(|| MermaidError::Parse("empty Mermaid diagram".into()))?;

    let first_word = first_line
        .split_whitespace()
        .next()
        .unwrap_or("")
        .trim_end_matches(';');

    let (kind, raw_svg) = if first_word.eq_ignore_ascii_case("flowchart")
        || first_word.eq_ignore_ascii_case("graph")
    {
        (DiagramKind::Flowchart, flowchart::render_lines(&pre.lines)?)
    } else if first_word.eq_ignore_ascii_case("sequenceDiagram") {
        (DiagramKind::Sequence, sequence::render_lines(&pre.lines)?)
    } else if first_word.eq_ignore_ascii_case("classDiagram")
        || first_word.eq_ignore_ascii_case("classDiagram-v2")
    {
        (DiagramKind::Class, class_diagram::render_lines(&pre.lines)?)
    } else if first_word.eq_ignore_ascii_case("stateDiagram")
        || first_word.eq_ignore_ascii_case("stateDiagram-v2")
    {
        (DiagramKind::State, state::render_lines(&pre.lines)?)
    } else if first_word.eq_ignore_ascii_case("erDiagram") {
        (DiagramKind::Er, er::render_lines(&pre.lines)?)
    } else if first_word.eq_ignore_ascii_case("gantt") {
        (DiagramKind::Gantt, gantt::render_lines(&pre.lines)?)
    } else {
        return Err(MermaidError::UnsupportedDiagram(format!(
            "`{first_word}` (supported: flowchart, sequenceDiagram, classDiagram, stateDiagram, erDiagram, gantt)"
        )));
    };

    let sanitized = sanitizer::sanitize_svg(&raw_svg, MAX_SVG_BYTES)
        .ok_or(MermaidError::SanitizationRejected)?;
    Ok((kind, sanitized))
}

/// Renders a Mermaid diagram to a standalone themed SVG suitable for hosts
/// without external HTML/CSS stylesheets (such as native macOS `NSImage`
/// rasterisation via the C FFI).
///
/// The themed SVG is re-validated through [`sanitizer::sanitize_svg`] before
/// returning so the allowlist security gate is never bypassed.
pub fn render_mermaid_standalone_svg(
    source: &str,
    appearance: MermaidAppearance,
) -> Result<(DiagramKind, String), MermaidError> {
    let (kind, svg) = render_mermaid_svg(source)?;
    let themed = svg::apply_standalone_theme(&svg, appearance);
    let sanitized = sanitizer::sanitize_svg(&themed, MAX_SVG_BYTES)
        .ok_or(MermaidError::SanitizationRejected)?;
    Ok((kind, sanitized))
}

/// Variant of [`render_mermaid_standalone_svg`] for callers holding separate
/// dark and high-contrast flags; maps them through
/// [`MermaidAppearance::from_flags`].
pub fn render_mermaid_standalone_svg_with_contrast(
    source: &str,
    dark: bool,
    high_contrast: bool,
) -> Result<(DiagramKind, String), MermaidError> {
    render_mermaid_standalone_svg(source, MermaidAppearance::from_flags(dark, high_contrast))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_all_six_diagram_types_to_sanitized_svg() {
        let cases: &[(&str, DiagramKind)] = &[
            (
                "flowchart TD\n  A[Start] --> B{Valid?}\n  B -->|Yes| C([Export])\n  B -->|No| D[Fallback]",
                DiagramKind::Flowchart,
            ),
            (
                "sequenceDiagram\n  participant Author\n  participant markdev-html\n  participant Sanitizer\n  Author->>markdev-html: Parse Mermaid\n  markdev-html->>Sanitizer: Validate SVG\n  Sanitizer-->>Author: Embed Static Output",
                DiagramKind::Sequence,
            ),
            (
                "classDiagram\n  class Renderer {\n    +render(src)\n    -sanitize(svg)\n  }\n  class MermaidEngine\n  Renderer <|-- MermaidEngine : implements",
                DiagramKind::Class,
            ),
            (
                "stateDiagram-v2\n  [*] --> Parsing\n  Parsing --> Sanitized : ok\n  Parsing --> Fallback : error\n  Sanitized --> [*]",
                DiagramKind::State,
            ),
            (
                "erDiagram\n  Document ||--o{ Diagram : contains\n  Document {\n    string id PK\n    string title\n  }\n  Diagram {\n    string id PK\n    string mermaid_src\n  }",
                DiagramKind::Er,
            ),
            (
                "gantt\n  title Release Plan\n  dateFormat YYYY-MM-DD\n  section Core\n  Parser :done, p1, 2026-01-01, 5d\n  Sanitizer :active, s1, after p1, 3d",
                DiagramKind::Gantt,
            ),
        ];

        for (src, expected_kind) in cases {
            let (kind, svg) =
                render_mermaid_svg(src).unwrap_or_else(|e| panic!("{expected_kind:?}: {e}"));
            assert_eq!(kind, *expected_kind);
            assert!(svg.starts_with("<svg "));
            assert!(svg.ends_with("</svg>"));
            assert!(!svg.to_ascii_lowercase().contains("<script"));
            assert!(!svg.to_ascii_lowercase().contains("foreignobject"));
            assert!(!svg.to_ascii_lowercase().contains("onload"));

            let html = render_mermaid_block(src);
            assert!(html.contains("<figure class=\"mermaid-diagram\""));
            assert!(html.contains("<details class=\"mermaid-source\">"));
            assert!(html.contains("<code class=\"language-mermaid\">"));
        }
    }

    #[test]
    fn adversarial_labels_are_escaped_and_inert() {
        let src = r#"flowchart LR
  A["<script>alert(1)</script>"] --> B["<img src=x onerror=alert(1)>"]"#;
        let (_kind, svg) = render_mermaid_svg(src).expect("labels should be escaped safely");
        assert!(!svg.contains("<script>"));
        assert!(!svg.contains("<img "));
        assert!(svg.contains("&lt;script&gt;alert(1)&lt;/script&gt;"));
    }

    #[test]
    fn strips_click_callbacks_and_remote_theme_directives_to_inert_svg() {
        let click_src = "flowchart TD\n  A --> B\n  click A \"javascript:alert(1)\"";
        let (kind, svg) =
            render_mermaid_svg(click_src).expect("click line should be stripped cleanly");
        assert_eq!(kind, DiagramKind::Flowchart);
        let lower_svg = svg.to_ascii_lowercase();
        assert!(svg.starts_with("<svg ") && svg.ends_with("</svg>"));
        assert!(!lower_svg.contains("javascript:"));
        assert!(!lower_svg.contains("<script"));
        assert!(!lower_svg.contains("<a "));
        assert!(!lower_svg.contains("onclick"));
        let html = render_mermaid_block(click_src);
        assert!(html.contains("<figure class=\"mermaid-diagram\""));
        assert!(!html.contains("class=\"mermaid-fallback\""));

        let remote_theme =
            "%%{init: {'themeURL': 'https://evil.example/theme.css'}}%%\nflowchart TD\n  A --> B";
        let (kind, svg) =
            render_mermaid_svg(remote_theme).expect("remote theme directive should be stripped");
        assert_eq!(kind, DiagramKind::Flowchart);
        let lower_remote = svg
            .to_ascii_lowercase()
            .replace("xmlns=\"http://www.w3.org/2000/svg\"", "");
        assert!(!lower_remote.contains("evil.example"));
        assert!(!lower_remote.contains("http://"));
        assert!(!lower_remote.contains("https://"));
        assert!(!lower_remote.contains("themeurl"));
    }

    #[test]
    fn enforces_node_and_input_budgets() {
        let mut huge_graph = String::from("flowchart TD\n");
        for i in 0..=MAX_NODES + 5 {
            huge_graph.push_str(&format!("  N{i}[Node {i}]\n"));
        }
        assert!(matches!(
            render_mermaid_svg(&huge_graph),
            Err(MermaidError::BudgetExceeded(_))
        ));
        let html = render_mermaid_block(&huge_graph);
        assert!(html.contains("class=\"mermaid-fallback\""));
    }

    #[test]
    fn diagram_types_it_does_not_draw_stay_plain_code_blocks() {
        for src in [
            "pie\n  \"A\" : 50",
            "mindmap\n  root((Notes))",
            "gitGraph\n  commit",
        ] {
            assert!(matches!(
                render_mermaid_svg(src),
                Err(MermaidError::UnsupportedDiagram(_))
            ));
            let html = render_mermaid_block(src);
            assert!(!html.contains("mermaid-fallback"), "{src}: {html}");
            assert!(!html.contains("mermaid-error"), "{src}: {html}");
            assert!(
                html.starts_with("<pre tabindex=\"0\"><code class=\"language-mermaid\">"),
                "{src}: {html}"
            );
        }
        // Escaped like any other code block: the source is shown, never run.
        let html = render_mermaid_block("pie\n  \"<b>A</b>\" : 50");
        assert!(html.contains("&lt;b&gt;"), "{html}");
        assert!(!html.contains("<b>"), "{html}");
    }

    #[test]
    fn sequence_control_blocks_render_to_sanitized_svg() {
        for kw in ["loop", "alt", "opt", "par", "critical", "break", "rect"] {
            let src = format!(
                "sequenceDiagram\n  Alice->>Bob: Start\n  {kw} Check <script>alert(1)</script>\n    Bob-->>Alice: OK\n  end"
            );
            let (kind, svg) =
                render_mermaid_svg(&src).unwrap_or_else(|e| panic!("block `{kw}` failed: {e}"));
            assert_eq!(kind, DiagramKind::Sequence);
            assert!(
                svg.contains("class=\"md-subgraph\""),
                "block `{kw}` missing frame rect: {svg}"
            );
            assert!(
                svg.contains(&format!(
                    "{kw} [Check &lt;script&gt;alert(1)&lt;/script&gt;]"
                )),
                "block `{kw}` missing escaped badge: {svg}"
            );
            assert!(!svg.to_ascii_lowercase().contains("<script"));
        }

        let branching = r#"sequenceDiagram
  Client->>Server: Request
  alt Cache hit
    Server-->>Client: 200 Cached
  else Cache miss
    par Fetch DB
      Server->>DB: SELECT
    and Warm metrics
      Server->>Metrics: Increment
    end
    opt Retry
      Server-->>Client: 200 Fresh
    end
  end"#;
        let (kind, svg) =
            render_mermaid_svg(branching).expect("alt/else and par/and should render");
        assert_eq!(kind, DiagramKind::Sequence);
        assert!(svg.contains("alt [Cache hit]"));
        assert!(svg.contains("[Cache miss]"));
        assert!(svg.contains("par [Fetch DB]"));
        assert!(svg.contains("[Warm metrics]"));
        assert!(svg.contains("opt [Retry]"));
    }

    #[test]
    fn sequence_deeply_nested_blocks_clamp_frame_width_and_enforce_budget() {
        let mut deeply_nested = String::from("sequenceDiagram\n  A->>B: Start\n");
        for i in 0..25 {
            deeply_nested.push_str(&format!("  loop Level {i}\n"));
        }
        deeply_nested.push_str("  B-->>A: Inner\n");
        for _ in 0..25 {
            deeply_nested.push_str("  end\n");
        }
        let (kind, svg) =
            render_mermaid_svg(&deeply_nested).expect("deeply nested blocks should render");
        assert_eq!(kind, DiagramKind::Sequence);
        assert!(!svg.contains("width=\"-"), "negative rect width in {svg}");
        assert!(!svg.contains("width=\"0\""), "zero rect width in {svg}");

        let mut too_many_blocks = String::from("sequenceDiagram\n  A->>B: Start\n");
        for _ in 0..=(MAX_EDGES / 2) {
            too_many_blocks.push_str("  loop Tick\n  end\n");
        }
        assert!(matches!(
            render_mermaid_svg(&too_many_blocks),
            Err(MermaidError::BudgetExceeded(_))
        ));
    }

    #[test]
    fn sequence_unclosed_block_returns_parse_error() {
        let src = "sequenceDiagram\n  loop Forever\n    Alice->>Bob: ping";
        assert!(matches!(
            render_mermaid_svg(src),
            Err(MermaidError::Parse(_))
        ));
        let html = render_mermaid_block(src);
        assert!(html.contains("class=\"mermaid-fallback\""));
    }

    #[test]
    fn gantt_titles_with_special_punctuation_and_schemes_render_safely() {
        let titles = [
            "Release @team `v2.0` \\ core",
            "Sync data: pipeline via https://example.test",
            "<script>alert(1)</script> Q4 Roadmap",
        ];
        for title in titles {
            let src = format!(
                "gantt\n  title {title}\n  dateFormat YYYY-MM-DD\n  section Core\n  Build :done, b1, 2026-01-01, 2d"
            );
            let (kind, svg) =
                render_mermaid_svg(&src).unwrap_or_else(|e| panic!("title `{title}` failed: {e}"));
            assert_eq!(kind, DiagramKind::Gantt);
            assert!(
                svg.contains("aria-label=\"Gantt chart with 1 tasks\""),
                "expected static aria-label for `{title}`: {svg}"
            );
            assert!(!svg.to_ascii_lowercase().contains("<script"));
            assert!(svg.contains(&svg::escape_xml(title)));
        }
    }

    #[test]
    fn malformed_syntax_falls_back_gracefully() {
        for bad in [
            "sequenceDiagram\n  Alice -> Bob\n  loop Forever\n    Alice->>Bob: hi",
            "gantt\n  section Broken\n  TaskWithNoColon",
            "flowchart TD\n  A[Unclosed",
        ] {
            let html = render_mermaid_block(bad);
            assert!(html.contains("class=\"mermaid-fallback\""), "{bad}: {html}");
            assert!(html.contains("class=\"mermaid-error\""), "{bad}: {html}");
            assert!(
                html.contains("<pre tabindex=\"0\"><code class=\"language-mermaid\">"),
                "{bad}: {html}"
            );
        }
    }

    #[test]
    fn standalone_svg_high_contrast_uses_distinct_palettes() {
        let src = "flowchart LR\n  A[Start] --> B[End]";
        let (_, light_std) = render_mermaid_standalone_svg_with_contrast(src, false, false)
            .expect("standard light SVG");
        let (_, light_hc) = render_mermaid_standalone_svg_with_contrast(src, false, true)
            .expect("high-contrast light SVG");
        let (_, dark_std) = render_mermaid_standalone_svg_with_contrast(src, true, false)
            .expect("standard dark SVG");
        let (_, dark_hc) = render_mermaid_standalone_svg_with_contrast(src, true, true)
            .expect("high-contrast dark SVG");

        assert_ne!(light_std, light_hc);
        assert_ne!(dark_std, dark_hc);
        // Hex case follows the generated palette; compare case-insensitively.
        let (light_hc, dark_hc) = (light_hc.to_ascii_lowercase(), dark_hc.to_ascii_lowercase());
        assert!(light_hc.contains("fill=\"#ffffff\""));
        assert!(light_hc.contains("#000000"));
        assert!(dark_hc.contains("fill=\"#000000\""));
        assert!(dark_hc.contains("#ffffff"));
    }
}
