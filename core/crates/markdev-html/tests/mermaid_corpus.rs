//! Canonical Mermaid `.mmd` fixture corpus and deterministic golden SVG conformance tests.
//!
//! To intentionally regenerate golden `.svg` snapshots after a deliberate layout
//! or rendering change, run:
//!
//! ```sh
//! UPDATE_MERMAID_GOLDENS=1 cargo test --locked -p markdev-html --features mermaid --test mermaid_corpus
//! ```

#![cfg(feature = "mermaid")]

use std::collections::BTreeMap;
use std::fs;
use std::panic::{self, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use markdev_html::mermaid::{
    render_mermaid_block, render_mermaid_standalone_svg, render_mermaid_svg, DiagramKind,
    MermaidAppearance, MermaidError,
};

fn fixtures_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests")
        .join("fixtures")
        .join("mermaid")
}

fn collect_mmd_fixtures() -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = fs::read_dir(fixtures_dir())
        .expect("fixtures/mermaid directory must exist")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("mmd"))
        .collect();
    files.sort();
    assert!(
        !files.is_empty(),
        "expected at least one .mmd fixture in tests/fixtures/mermaid/"
    );
    files
}

fn expected_kind_from_filename(stem: &str) -> DiagramKind {
    if stem.starts_with("flowchart_") {
        DiagramKind::Flowchart
    } else if stem.starts_with("sequence_") {
        DiagramKind::Sequence
    } else if stem.starts_with("class_") {
        DiagramKind::Class
    } else if stem.starts_with("state_") {
        DiagramKind::State
    } else if stem.starts_with("er_") {
        DiagramKind::Er
    } else if stem.starts_with("gantt_") {
        DiagramKind::Gantt
    } else {
        panic!("fixture filename `{stem}.mmd` must start with a known diagram kind prefix");
    }
}

#[test]
fn corpus_matches_deterministic_golden_svgs() {
    let update = std::env::var("UPDATE_MERMAID_GOLDENS").is_ok_and(|v| v == "1");
    let fixtures = collect_mmd_fixtures();
    assert!(
        fixtures.len() >= 16,
        "expected comprehensive corpus of >= 16 fixtures, found {}",
        fixtures.len()
    );

    for mmd_path in &fixtures {
        let stem = mmd_path.file_stem().unwrap().to_str().unwrap();
        let expected_kind = expected_kind_from_filename(stem);
        let source = fs::read_to_string(mmd_path)
            .unwrap_or_else(|e| panic!("failed to read {}: {e}", mmd_path.display()));

        let (kind, svg) = render_mermaid_svg(&source)
            .unwrap_or_else(|e| panic!("fixture `{stem}` failed to render: {e}"));
        assert_eq!(kind, expected_kind, "fixture `{stem}` kind mismatch");

        // Determinism: a second render must be byte-for-byte identical.
        let (kind2, svg2) = render_mermaid_svg(&source).expect("second render");
        assert_eq!(kind, kind2);
        assert_eq!(svg, svg2, "fixture `{stem}` rendered non-deterministically");

        // Basic SVG hygiene invariants.
        assert!(svg.starts_with("<svg "), "fixture `{stem}` missing <svg>");
        assert!(svg.ends_with("</svg>"), "fixture `{stem}` missing </svg>");
        let lower = svg.to_ascii_lowercase();
        assert!(
            !lower.contains("<script"),
            "fixture `{stem}` contains <script"
        );
        assert!(
            !lower.contains("foreignobject"),
            "fixture `{stem}` contains foreignObject"
        );
        assert!(
            !lower.contains("javascript:"),
            "fixture `{stem}` contains javascript:"
        );

        // Standalone themed renders (all 4 appearances) must also succeed and pass sanitizer.
        for appearance in MermaidAppearance::all() {
            let (s_kind, standalone) = render_mermaid_standalone_svg(&source, appearance)
                .unwrap_or_else(|e| {
                    panic!("standalone render `{stem}` (appearance={appearance:?}) failed: {e}")
                });
            assert_eq!(s_kind, expected_kind);
            assert!(standalone.starts_with("<svg "));
            assert!(standalone.ends_with("</svg>"));
            assert!(
                standalone.contains("fill=") || standalone.contains("stroke="),
                "standalone SVG for `{stem}` (appearance={appearance:?}) must carry inline theme attributes"
            );
        }

        // Golden SVG snapshot comparison.
        let golden_path = mmd_path.with_extension("svg");
        if update {
            fs::write(&golden_path, format!("{svg}\n"))
                .unwrap_or_else(|e| panic!("failed to write {}: {e}", golden_path.display()));
        } else {
            let expected_svg = fs::read_to_string(&golden_path).unwrap_or_else(|e| {
                panic!(
                    "missing golden snapshot {} ({e}); run with UPDATE_MERMAID_GOLDENS=1",
                    golden_path.display()
                )
            });
            assert_eq!(
                svg.trim(),
                expected_svg.trim(),
                "golden SVG mismatch for `{stem}` (run with UPDATE_MERMAID_GOLDENS=1 if intentional)"
            );
        }
    }
}

#[test]
fn corpus_structural_invariants_hold() {
    let dir = fixtures_dir();

    // Flowchart nested subgraphs & subgraph-targeted edges
    let fc_sub = fs::read_to_string(dir.join("flowchart_nested_subgraphs.mmd")).unwrap();
    let (_, svg) = render_mermaid_svg(&fc_sub).unwrap();
    assert!(svg.matches("class=\"md-subgraph\"").count() >= 2);
    assert!(!svg.contains(">Backend</text>")); // titled "Backend Services", never phantom node

    // Flowchart multiline <br/> + allowlisted formatting + YAML frontmatter + quoted %%
    let fc_fmt = fs::read_to_string(dir.join("flowchart_multiline_formatting.mmd")).unwrap();
    let (_, svg) = render_mermaid_svg(&fc_fmt).unwrap();
    assert!(
        svg.contains("<tspan"),
        "expected multiline <tspan> in {svg}"
    );
    assert!(
        !svg.contains("&lt;b&gt;"),
        "benign <b> should be stripped: {svg}"
    );
    assert!(
        !svg.contains("&lt;code&gt;"),
        "benign <code> should be stripped: {svg}"
    );
    assert!(!svg.contains("&lt;br"), "<br/> should split lines: {svg}");
    assert!(
        svg.contains("100%% Done"),
        "quoted %% must be preserved: {svg}"
    );

    // Sequence control blocks
    let seq_ctrl = fs::read_to_string(dir.join("sequence_control_blocks.mmd")).unwrap();
    let (_, svg) = render_mermaid_svg(&seq_ctrl).unwrap();
    assert!(svg.matches("class=\"md-subgraph\"").count() >= 5);
    assert!(svg.contains("loop [Retry up to 3x]"));
    assert!(svg.contains("alt [Cache hit]"));
    assert!(svg.contains("opt [Telemetry enabled]"));
    assert!(svg.contains("par [Audit]"));
    assert!(svg.contains("critical [Persist]"));

    // Sequence activations: leading/trailing +/- shorthands must not create phantom participants
    let seq_act = fs::read_to_string(dir.join("sequence_activations.mmd")).unwrap();
    let (_, svg) = render_mermaid_svg(&seq_act).unwrap();
    assert!(svg.contains("aria-label=\"Sequence diagram with 3 participants\""));
    assert!(!svg.contains(">+B<"));
    assert!(!svg.contains(">-A<"));

    // Class generics & cardinality
    let cls = fs::read_to_string(dir.join("class_generics_cardinality.mmd")).unwrap();
    let (_, svg) = render_mermaid_svg(&cls).unwrap();
    assert!(
        svg.contains("&lt;T&gt;"),
        "generic ~T~ should render as <T>: {svg}"
    );
    assert!(
        svg.contains("0..*"),
        "cardinality 0..* should render: {svg}"
    );

    // Composite state container
    let st = fs::read_to_string(dir.join("state_composite.mmd")).unwrap();
    let (_, svg) = render_mermaid_svg(&st).unwrap();
    assert!(svg.contains("class=\"md-subgraph\""));
    assert!(svg.contains(">Active</text>"));

    // ER direction directive does not create phantom entity
    let er = fs::read_to_string(dir.join("er_direction.mmd")).unwrap();
    let (_, svg) = render_mermaid_svg(&er).unwrap();
    assert!(
        !svg.contains(">direction<"),
        "phantom direction entity in {svg}"
    );

    // Gantt non-ISO dateFormat & excludes
    let gantt = fs::read_to_string(dir.join("gantt_non_iso_excludes.mmd")).unwrap();
    let (_, svg) = render_mermaid_svg(&gantt).unwrap();
    assert!(svg.contains("Design"));
    assert!(svg.contains("Launch"));
}

#[test]
fn adversarial_and_security_inputs_are_inert_or_rejected() {
    // 1. Unsafe HTML/SVG tags inside labels must be XML-escaped, never stripped or active.
    let xss = r#"flowchart LR
  A["<script>alert(1)</script>"] --> B["<img src=x onerror=alert(1)>"]
  B --> C["<b onclick=\"alert(1)\">bold</b>"]
  C --> D["<svg onload=alert(1)>"]"#;
    let (_, svg) = render_mermaid_svg(xss).expect("XSS labels must render safely escaped");
    assert!(!svg.contains("<script>"));
    assert!(!svg.contains("<img "));
    assert!(!svg.contains("<b "));
    assert!(!svg.contains("<svg onload"));
    assert!(svg.contains("&lt;script&gt;"));
    assert!(svg.contains("&lt;b onclick="));

    // 2. Multiline %%{init:...}%% directive with remote themeURL is stripped to inert SVG.
    let multiline_evil_init = "\
%%{init: {
  'theme': 'base',
  'themeURL': 'https://evil.example/theme.css'
}}%%
flowchart TD
  A --> B";
    let (kind, svg) =
        render_mermaid_svg(multiline_evil_init).expect("multiline init directive should strip");
    assert_eq!(kind, DiagramKind::Flowchart);
    let lower_init = svg
        .to_ascii_lowercase()
        .replace("xmlns=\"http://www.w3.org/2000/svg\"", "");
    assert!(!lower_init.contains("evil.example"));
    assert!(!lower_init.contains("https://"));
    assert!(!lower_init.contains("http://"));
    assert!(!lower_init.contains("<script"));

    // 3. Click callbacks are stripped to inert SVG with no links or event handlers.
    let click_cb = "flowchart TD\n  A --> B\n  click A call evilFn()";
    let (kind, svg) = render_mermaid_svg(click_cb).expect("click callback should strip");
    assert_eq!(kind, DiagramKind::Flowchart);
    let lower_click = svg.to_ascii_lowercase();
    assert!(!lower_click.contains("evilfn"));
    assert!(!lower_click.contains("onclick"));
    assert!(!lower_click.contains("<a "));
    assert!(!lower_click.contains("<script"));

    // 4. Unsupported diagram types stay plain escaped code blocks without error banner.
    for unsupported in [
        "pie\n  \"A\" : 40",
        "xychart-beta\n  x-axis [a, b]\n  bar [1, 2]",
    ] {
        assert!(matches!(
            render_mermaid_svg(unsupported),
            Err(MermaidError::UnsupportedDiagram(_))
        ));
        let html = render_mermaid_block(unsupported);
        assert!(html.starts_with("<pre tabindex=\"0\"><code class=\"language-mermaid\">"));
        assert!(!html.contains("mermaid-error"));
    }
}

/// Every parser walks its lines by byte offset, and a note is untrusted input.
/// Through `md_mermaid_render` a panic cannot unwind into Swift, so it aborts
/// the app: a character landing where a parser slices takes MarkDev down with
/// the note that holds it. Inserting multibyte text at every character
/// boundary of every fixture puts one at each offset a parser can reach.
#[test]
fn multibyte_text_at_any_position_never_panics() {
    let inserts = ["\u{1F600}\u{202E}", "\u{e9}"];

    // Record where each panic happened, on this thread only, so the report
    // names every distinct site at once instead of the first one hit.
    let this_thread = std::thread::current().id();
    let previous = Arc::new(panic::take_hook());
    let sites: Arc<Mutex<BTreeMap<String, String>>> = Arc::default();
    let current_input: Arc<Mutex<String>> = Arc::default();
    {
        let previous = Arc::clone(&previous);
        let sites = Arc::clone(&sites);
        let current_input = Arc::clone(&current_input);
        panic::set_hook(Box::new(move |info| {
            if std::thread::current().id() != this_thread {
                return previous(info);
            }
            let site = info
                .location()
                .map(|l| format!("{}:{}", l.file(), l.line()))
                .unwrap_or_else(|| String::from("<unknown>"));
            let input = current_input.lock().map(|s| s.clone()).unwrap_or_default();
            if let Ok(mut sites) = sites.lock() {
                sites.entry(site).or_insert(input);
            }
        }));
    }

    let mut renders = 0usize;
    let mut panicked = 0usize;
    for path in collect_mmd_fixtures() {
        let source = fs::read_to_string(&path).expect("fixture is readable");
        let boundaries = source
            .char_indices()
            .map(|(at, _)| at)
            .chain([source.len()]);
        for at in boundaries {
            for insert in inserts {
                let mutated = format!("{}{insert}{}", &source[..at], &source[at..]);
                if let Ok(mut current) = current_input.lock() {
                    current.clone_from(&mutated);
                }
                renders += 1;
                if panic::catch_unwind(AssertUnwindSafe(|| render_mermaid_svg(&mutated))).is_err() {
                    panicked += 1;
                }
            }
        }
    }

    drop(panic::take_hook());
    panic::set_hook(Box::new(move |info| previous(info)));

    let sites = sites.lock().map(|s| s.clone()).unwrap_or_default();
    let report: Vec<String> = sites
        .iter()
        .map(|(site, input)| format!("{site}\n  first input: {input:?}"))
        .collect();
    assert_eq!(
        panicked,
        0,
        "{panicked} of {renders} renders panicked, at {} site(s):\n{}",
        sites.len(),
        report.join("\n")
    );
}

#[test]
fn extreme_gantt_durations_degrade_cleanly_without_hanging() {
    let cases = [
        "gantt\n  dateFormat YYYY-MM-DD\n  Task :a1, 2026-01-01, 9223372036854775807d",
        "gantt\n  dateFormat YYYY-MM-DD\n  Task :a1, 2026-01-01, 9223372036854775807w",
        "gantt\n  dateFormat YYYY-MM-DD\n  Task :a1, 2026-01-01, 9223372036854775807h",
        "gantt\n  dateFormat YYYY-MM-DD\n  Task :a1, 2026-01-01, 999999999999999999999999999d",
        "gantt\n  dateFormat YYYY-MM-DD\n  excludes weekends\n  Task :a1, 2026-01-01, 500000000d",
    ];

    let started = std::time::Instant::now();
    for src in cases {
        assert!(
            matches!(
                render_mermaid_svg(src),
                Err(MermaidError::BudgetExceeded(_))
            ),
            "expected BudgetExceeded for:\n{src}"
        );
        let html = render_mermaid_block(src);
        assert!(
            html.contains("mermaid-error"),
            "expected fallback notice for:\n{src}"
        );
        assert!(
            html.contains("<code class=\"language-mermaid\">"),
            "expected preserved source block for:\n{src}"
        );
    }
    assert!(
        started.elapsed() < std::time::Duration::from_secs(1),
        "extreme Gantt inputs took {:?}, expected bounded fast rejection",
        started.elapsed()
    );
}
