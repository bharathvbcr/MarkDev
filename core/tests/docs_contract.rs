//! The documentation is a declaration layer, and nothing was checking it.
//!
//! A number in prose compiles no matter what it says, and goes on reading
//! correctly long after the thing it describes has moved. For a performance
//! table the drift is worse than cosmetic: a budget nobody enforces reads
//! exactly like one that is enforced, and the first person to trust it is the
//! one who ships the regression.
//!
//! That had happened here. `docs/performance.md` was headed "Every subsystem
//! has an explicit, automated performance gate" over a column called
//! "Automated Gate", and three of its four rows named a gate the suite does not
//! apply:
//!
//!   * Incremental Shift claimed `< 0.05ms` (Release). No timing assertion
//!     exists anywhere; `incremental.rs` gates the *behaviour* — that a prose
//!     edit yields `Reparse::Shifted` — and never the duration.
//!   * Editor Keystroke claimed `< 16.6ms` (Debug). The test asserts `< 0.050`,
//!     fifty milliseconds, and its own comment says the frame budget is
//!     "deliberately *not* asserted" and that release performance is
//!     "currently **unverified**".
//!   * Caret Navigation claimed `< 2.0ms`. The test asserts one frame budget,
//!     16.6ms — eight times looser.
//!
//! In every case the *code* was the honest one. The tests explain at length why
//! they cannot assert the frame budget; only the document claimed they did.
//!
//! So the table is now derived from the assertions rather than maintained
//! beside them. Each row names the file and the literal that enforces it, and
//! this test reads both.

use std::fs;
use std::path::{Path, PathBuf};

/// The Rust crate sits one level below the repository root.
///
/// The path is baked into the test binary at compile time, so a `target/`
/// carried across a move of this repository serves binaries pointing at a
/// directory that no longer exists. Name the path when that happens —
/// `NotFound` alone reads as a missing checkout.
fn repo_root() -> PathBuf {
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
    manifest
        .join("..")
        .canonicalize()
        .unwrap_or_else(|e| panic!("repository root above {}: {e}", manifest.display()))
}

fn read(rel: &str) -> String {
    let p = repo_root().join(rel);
    fs::read_to_string(&p).unwrap_or_else(|e| panic!("read {}: {e}", p.display()))
}

/// One row of the performance table, and the assertion that backs it.
struct Gate {
    /// The subsystem name as the table spells it.
    subsystem: &'static str,
    /// The gate the table states, verbatim, or None for a row that declares
    /// itself ungated.
    documented: Option<&'static str>,
    /// The file the table names as enforcing it.
    enforced_in: &'static str,
    /// A literal that must appear in that file for the gate to be real. For the
    /// ungated row this is the behavioural assertion standing in for a timing
    /// one.
    assertion: &'static str,
}

const GATES: &[Gate] = &[
    Gate {
        subsystem: "Markdown Parser",
        documented: Some("`< 16.6ms` (Release)"),
        enforced_in: "core/tests/performance.rs",
        assertion: "median < 16.6",
    },
    Gate {
        subsystem: "Incremental Shift",
        documented: None,
        enforced_in: "core/tests/incremental.rs",
        assertion: "Reparse::Shifted",
    },
    Gate {
        subsystem: "Editor Keystroke",
        documented: Some("`< 50ms` (Debug)"),
        enforced_in: "app/Tests/EditorPerformanceTests.swift",
        assertion: "keystroke.best, 0.050",
    },
    Gate {
        subsystem: "Caret Navigation",
        documented: Some("`< 16.6ms` (one frame)"),
        enforced_in: "app/Tests/EditorPerformanceTests.swift",
        assertion: "caret.best, Self.frameBudget",
    },
];

/// Pull one row out of the performance table by its subsystem name.
fn table_row(body: &str, subsystem: &str) -> String {
    let needle = format!("| **{subsystem}** |");
    body.lines()
        .find(|l| l.starts_with(&needle))
        .unwrap_or_else(|| {
            panic!(
                "docs/performance.md has no row for {subsystem:?}; \
                 the table was restructured and this guard no longer reads it"
            )
        })
        .to_string()
}

/// Every documented gate must be the gate the suite actually applies.
#[test]
fn each_documented_gate_is_the_one_the_suite_enforces() {
    let doc = read("docs/performance.md");

    for gate in GATES {
        let row = table_row(&doc, gate.subsystem);

        // The row must point at the file it claims enforces it.
        assert!(
            row.contains(gate.enforced_in),
            "{}: the table does not name {} as its enforcing file:\n  {row}",
            gate.subsystem,
            gate.enforced_in
        );

        // And that file must actually carry the assertion.
        let source = read(gate.enforced_in);
        assert!(
            source.contains(gate.assertion),
            "{}: {} no longer contains `{}` — the gate moved or was removed, \
             so the table is now describing a check that does not run",
            gate.subsystem,
            gate.enforced_in,
            gate.assertion
        );

        match gate.documented {
            Some(text) => assert!(
                row.contains(text),
                "{}: the table states a gate other than {text:?}:\n  {row}",
                gate.subsystem
            ),
            None => assert!(
                row.contains("no timing gate"),
                "{}: this subsystem has no timing assertion, so its row must say \
                 so rather than name a budget:\n  {row}",
                gate.subsystem
            ),
        }
    }
}

/// A row must never claim a gate tighter than the assertion behind it.
///
/// This is the direction that actually hurts. A doc claiming a *looser* gate
/// than reality is merely modest; one claiming a tighter gate invites a reader
/// to rely on a guarantee nothing produces. Both of the Swift rows were wrong
/// in exactly that direction before this file existed — 2.0ms documented
/// against 16.6ms enforced, and 16.6ms documented against 50ms enforced.
#[test]
fn no_row_claims_a_tighter_gate_than_is_enforced() {
    let doc = read("docs/performance.md");

    // (subsystem, documented ms, enforced ms) — the enforced figure is read
    // from source below rather than trusted from here.
    let checks: &[(&str, f64, &str, &str)] = &[
        (
            "Markdown Parser",
            16.6,
            "core/tests/performance.rs",
            "median < ",
        ),
        (
            "Editor Keystroke",
            50.0,
            "app/Tests/EditorPerformanceTests.swift",
            "keystroke.best, ",
        ),
    ];

    for (subsystem, documented_ms, file, prefix) in checks {
        let row = table_row(&doc, subsystem);
        assert!(
            row.contains(&format!("{documented_ms}")) || row.contains("16.6"),
            "{subsystem}: the row no longer states {documented_ms}ms:\n  {row}"
        );

        let source = read(file);
        let idx = source
            .find(prefix)
            .unwrap_or_else(|| panic!("{file} no longer contains {prefix:?}"));
        let tail: String = source[idx + prefix.len()..]
            .chars()
            .take_while(|c| c.is_ascii_digit() || *c == '.')
            .collect();
        let enforced: f64 = tail
            .parse()
            .unwrap_or_else(|e| panic!("{file}: cannot read a number after {prefix:?}: {e}"));

        // Swift asserts in seconds, Rust in milliseconds.
        let enforced_ms = if file.ends_with(".swift") {
            enforced * 1000.0
        } else {
            enforced
        };

        assert!(
            *documented_ms <= enforced_ms + f64::EPSILON,
            "{subsystem}: the table documents a {documented_ms}ms gate while the suite \
             enforces {enforced_ms}ms — a reader would rely on a bound nothing produces"
        );
    }
}

/// The README and the performance doc must agree on the *gate*.
///
/// The same table lives in both, and two copies of a number drift the moment
/// one is edited — the README being the copy most people read.
///
/// The comparison is column-wise on purpose. A first draft matched any
/// `< Nms` token in either row and immediately failed on a correct pair,
/// because both tables carry a Target Budget column as well as an Enforced
/// Gate column, and `16.6ms` appears in one of each for different reasons.
/// Comparing whole rows conflates the two numbers this change exists to
/// separate.
fn gate_cell(row: &str, index: usize) -> String {
    row.split('|')
        .map(str::trim)
        .filter(|c| !c.is_empty())
        .nth(index)
        .unwrap_or_else(|| panic!("row has no column {index}: {row}"))
        .to_string()
}

#[test]
fn the_readme_and_the_performance_doc_agree() {
    let readme = read("README.md");
    let doc = read("docs/performance.md");

    // README:  Measurement | Target Budget | Enforced Gate | Measured
    // docs:    Subsystem | Measurement Target | Enforced Gate | Enforced In | Baseline
    const README_GATE: usize = 2;
    const DOC_GATE: usize = 2;

    for (readme_row, doc_subsystem) in [
        ("Release Parse (10k lines)", "Markdown Parser"),
        ("Prose Keystroke (10k lines)", "Editor Keystroke"),
        ("Caret Navigation", "Caret Navigation"),
    ] {
        let r = gate_cell(&table_row(&readme, readme_row), README_GATE);
        let d = gate_cell(&table_row(&doc, doc_subsystem), DOC_GATE);
        assert_eq!(
            r, d,
            "README gives {readme_row} a gate of {r:?} while docs/performance.md \
             gives {doc_subsystem} {d:?}"
        );
    }
}

/// Relative links must resolve.
#[test]
fn every_relative_link_resolves() {
    let root = repo_root();
    let mut docs: Vec<String> = vec!["README.md".into()];
    for entry in fs::read_dir(root.join("docs")).expect("docs/").flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name.ends_with(".md") {
            docs.push(format!("docs/{name}"));
        }
    }
    assert!(docs.len() >= 5, "only {} documents found", docs.len());

    let mut checked = 0usize;
    let mut broken: Vec<String> = Vec::new();

    for rel in &docs {
        let body = read(rel);
        let base = root.join(rel).parent().expect("parent").to_path_buf();
        let chars: Vec<char> = body.chars().collect();
        let mut i = 0usize;
        while i < chars.len() {
            if chars[i] != '[' {
                i += 1;
                continue;
            }
            let Some(close) = (i + 1..chars.len()).find(|&j| chars[j] == ']') else {
                break;
            };
            if close + 1 >= chars.len() || chars[close + 1] != '(' {
                i += 1;
                continue;
            }
            let Some(end) =
                (close + 2..chars.len()).find(|&j| chars[j] == ')' || chars[j].is_whitespace())
            else {
                break;
            };
            if chars[end] != ')' {
                i = close + 1;
                continue;
            }
            let target: String = chars[close + 2..end].iter().collect();
            i = end + 1;

            let path = target.split('#').next().unwrap_or("");
            if path.is_empty()
                || path.starts_with("http://")
                || path.starts_with("https://")
                || path.starts_with("mailto:")
            {
                continue;
            }
            checked += 1;
            if !base.join(path).exists() {
                broken.push(format!("{rel}: {target}"));
            }
        }
    }

    assert!(
        checked >= 5,
        "only {checked} relative links checked; this guard is not reading the docs"
    );
    assert!(broken.is_empty(), "links that point at nothing: {broken:?}");
}

fn extract_managed_block(body: &str, name: &str) -> String {
    let start = format!("<!-- BEGIN GENERATED: {name} -->\n");
    let end = format!("\n<!-- END GENERATED: {name} -->");
    let after_start = body
        .split_once(&start)
        .unwrap_or_else(|| panic!("missing start marker `{start}`"))
        .1;
    after_start
        .split_once(&end)
        .unwrap_or_else(|| panic!("missing end marker `{end}`"))
        .0
        .to_string()
}

fn oxford_join(items: &[String]) -> String {
    match items.len() {
        0 => String::new(),
        1 => items[0].clone(),
        2 => format!("{} and {}", items[0], items[1]),
        _ => format!(
            "{}, and {}",
            items[..items.len() - 1].join(", "),
            items[items.len() - 1]
        ),
    }
}

#[derive(serde::Deserialize)]
struct MermaidContract {
    diagrams: Vec<MermaidContractDiagram>,
}

#[derive(serde::Deserialize)]
struct MermaidContractDiagram {
    label: String,
    native_editor: String,
    html_export: String,
}

#[derive(serde::Deserialize)]
struct PerfBaselineContract {
    fixture: PerfFixtureContract,
    gates: Vec<PerfGateContract>,
}

#[derive(serde::Deserialize)]
struct PerfFixtureContract {
    name: String,
    lines: usize,
    constructs: Vec<String>,
    excluded_constructs: Vec<String>,
}

#[derive(serde::Deserialize)]
struct PerfGateContract {
    subsystem: String,
    readme_label: Option<String>,
    target_budget: String,
    measurement_target: String,
    enforced_gate: String,
    enforced_in: String,
    historical_sample: String,
}

#[test]
fn markdown_support_table_matches_mermaid_capability_ledger() {
    let ledger: MermaidContract =
        serde_json::from_str(&read("contracts/conformance/mermaid_capabilities.json"))
            .expect("parse contracts/conformance/mermaid_capabilities.json");
    let native: Vec<String> = ledger
        .diagrams
        .iter()
        .filter(|d| d.native_editor == "supported")
        .map(|d| d.label.clone())
        .collect();
    let html: Vec<String> = ledger
        .diagrams
        .iter()
        .filter(|d| d.html_export == "supported")
        .map(|d| d.label.clone())
        .collect();

    let expected_mermaid_row = format!(
        "| Mermaid | Supported {} rendered natively; {} diagrams rendered as zero-JavaScript sanitized inline SVG in HTML export; unsupported or malformed input stays visible as a fallback notice with preserved source |",
        oxford_join(&native),
        oxford_join(&html)
    );

    let block = extract_managed_block(&read("docs/markdown-support.md"), "markdown-support-table");
    let actual_row = block
        .lines()
        .find(|line| line.starts_with("| Mermaid |"))
        .expect("docs/markdown-support.md managed block must contain a Mermaid row");
    assert_eq!(
        actual_row, expected_mermaid_row,
        "docs/markdown-support.md Mermaid row drifted from contracts/conformance/mermaid_capabilities.json — run `just sync-docs`"
    );
}

#[test]
fn website_mermaid_feature_matches_mermaid_capability_ledger() {
    let ledger: MermaidContract =
        serde_json::from_str(&read("contracts/conformance/mermaid_capabilities.json"))
            .expect("parse contracts/conformance/mermaid_capabilities.json");
    let html: Vec<String> = ledger
        .diagrams
        .iter()
        .filter(|d| d.html_export == "supported")
        .map(|d| d.label.clone())
        .collect();
    let native_only: Vec<String> = ledger
        .diagrams
        .iter()
        .filter(|d| d.native_editor == "supported" && d.html_export != "supported")
        .map(|d| d.label.clone())
        .collect();

    let base = format!(
        "Math, Mermaid diagrams ({}), tables, and local images render natively and export as zero-JavaScript inline SVG",
        oxford_join(&html)
    );
    let expected = if native_only.is_empty() {
        format!("<p>{base}.</p>")
    } else {
        format!(
            "<p>{base}; {} render in native preview only.</p>",
            oxford_join(&native_only)
        )
    };

    let actual = extract_managed_block(&read("website/index.html"), "website-mermaid-feature");
    assert_eq!(
        actual, expected,
        "website/index.html Mermaid feature card drifted from contracts/conformance/mermaid_capabilities.json — run `just sync-docs`"
    );
}

#[test]
fn performance_doc_and_readme_managed_blocks_match_baseline_manifest() {
    let baseline: PerfBaselineContract =
        serde_json::from_str(&read("contracts/perf/baseline.json"))
            .expect("parse contracts/perf/baseline.json");

    let mut expected_perf_table = vec![
        "| Subsystem | Measurement Target | Enforced Gate | Enforced In | Historical Local Sample |"
            .to_string(),
        "|---|---|---|---|---|".to_string(),
    ];
    for g in &baseline.gates {
        expected_perf_table.push(format!(
            "| **{}** | {} | {} | {} | {} |",
            g.subsystem, g.measurement_target, g.enforced_gate, g.enforced_in, g.historical_sample
        ));
    }
    let perf_doc = read("docs/performance.md");
    assert_eq!(
        extract_managed_block(&perf_doc, "performance-budgets-table"),
        expected_perf_table.join("\n"),
        "docs/performance.md budgets table drifted from contracts/perf/baseline.json — run `just sync-docs`"
    );

    let expected_fixture_desc = if baseline.fixture.excluded_constructs.is_empty() {
        format!(
            "The Rust parser benchmark parses a synthetic {}-line Markdown document (`{}`) containing {}.",
            format_with_commas(baseline.fixture.lines),
            baseline.fixture.name,
            oxford_join(&baseline.fixture.constructs),
        )
    } else {
        format!(
            "The Rust parser benchmark parses a synthetic {}-line Markdown document (`{}`) containing {} (it intentionally omits {}, which are covered by dedicated fixtures).",
            format_with_commas(baseline.fixture.lines),
            baseline.fixture.name,
            oxford_join(&baseline.fixture.constructs),
            oxford_join(&baseline.fixture.excluded_constructs),
        )
    };
    assert_eq!(
        extract_managed_block(&perf_doc, "performance-fixture-description"),
        expected_fixture_desc,
        "docs/performance.md fixture description drifted from contracts/perf/baseline.json — run `just sync-docs`"
    );

    let mut expected_readme_table = vec![
        "| Measurement | Target Budget | Enforced Gate |".to_string(),
        "| --- | --- | --- |".to_string(),
    ];
    for g in &baseline.gates {
        if let Some(label) = &g.readme_label {
            expected_readme_table.push(format!(
                "| **{label}** | {} | {} |",
                g.target_budget, g.enforced_gate
            ));
        }
    }
    assert_eq!(
        extract_managed_block(&read("README.md"), "readme-performance-table"),
        expected_readme_table.join("\n"),
        "README.md performance table drifted from contracts/perf/baseline.json — run `just sync-docs`"
    );
}

fn format_with_commas(n: usize) -> String {
    let digits = n.to_string();
    let mut out = String::with_capacity(digits.len() + digits.len() / 3);
    for (i, ch) in digits.chars().rev().enumerate() {
        if i > 0 && i % 3 == 0 {
            out.push(',');
        }
        out.push(ch);
    }
    out.chars().rev().collect()
}

#[derive(serde::Deserialize)]
struct WorkspaceCommandsContract {
    groups: Vec<WorkspaceCommandGroupContract>,
    commands: Vec<WorkspaceCommandEntryContract>,
}

#[derive(serde::Deserialize)]
struct WorkspaceCommandGroupContract {
    id: String,
    title: String,
}

#[derive(serde::Deserialize)]
struct WorkspaceCommandEntryContract {
    id: String,
    title: String,
    group: String,
    key: Option<String>,
    modifiers: Vec<String>,
    display: String,
    spaced_display: String,
    user_guide_shortcut: Option<String>,
    readme_shortcut: Option<String>,
    user_guide_action: Option<String>,
    readme_action: Option<String>,
    menu_wired: bool,
    in_settings: bool,
    in_user_guide: bool,
    in_readme: bool,
}

#[test]
fn workspace_commands_and_website_mermaid_managed_blocks_match_contracts() {
    let contract: WorkspaceCommandsContract =
        serde_json::from_str(&read("contracts/conformance/workspace_commands.json"))
            .expect("parse contracts/conformance/workspace_commands.json");

    let mut expected_user_guide = vec![
        "| Shortcut | Action |".to_string(),
        "| --- | --- |".to_string(),
    ];
    let mut expected_readme = vec![
        "| Shortcut | Action |".to_string(),
        "| --- | --- |".to_string(),
    ];

    for cmd in &contract.commands {
        if cmd.in_user_guide {
            let shortcut = cmd
                .user_guide_shortcut
                .clone()
                .unwrap_or_else(|| format!("`{}`", cmd.display));
            let action = cmd
                .user_guide_action
                .clone()
                .unwrap_or_else(|| cmd.title.clone());
            expected_user_guide.push(format!("| {shortcut} | {action} |"));
        }
        if cmd.in_readme {
            let shortcut = cmd
                .readme_shortcut
                .clone()
                .unwrap_or_else(|| format!("`{}`", cmd.spaced_display));
            let action = cmd
                .readme_action
                .clone()
                .unwrap_or_else(|| cmd.title.clone());
            expected_readme.push(format!("| {shortcut} | {action} |"));
        }
    }

    assert_eq!(
        extract_managed_block(&read("docs/user-guide.md"), "user-guide-shortcuts-table"),
        expected_user_guide.join("\n"),
        "docs/user-guide.md shortcuts table drifted from contracts/conformance/workspace_commands.json — run `just sync-docs`"
    );
    assert_eq!(
        extract_managed_block(&read("README.md"), "readme-shortcuts-table"),
        expected_readme.join("\n"),
        "README.md shortcuts table drifted from contracts/conformance/workspace_commands.json — run `just sync-docs`"
    );

    let ledger: MermaidContract =
        serde_json::from_str(&read("contracts/conformance/mermaid_capabilities.json"))
            .expect("parse contracts/conformance/mermaid_capabilities.json");
    let html_kinds: Vec<String> = ledger
        .diagrams
        .iter()
        .filter(|d| d.html_export == "supported")
        .map(|d| d.label.clone())
        .collect();
    assert_eq!(
        extract_managed_block(&read("website/index.html"), "website-mermaid-html-export"),
        oxford_join(&html_kinds),
        "website/index.html Mermaid HTML export list drifted from contracts/conformance/mermaid_capabilities.json — run `just sync-docs`"
    );
}

#[test]
fn swift_command_catalog_menus_and_settings_match_workspace_commands_contract() {
    let contract: WorkspaceCommandsContract =
        serde_json::from_str(&read("contracts/conformance/workspace_commands.json"))
            .expect("parse contracts/conformance/workspace_commands.json");
    let catalog = read("app/MarkDevKit/Workspace/WorkspaceCommandCatalog.swift");
    let menu = read("app/MarkDev/WorkspaceCommands.swift");
    let settings = read("app/MarkDev/SettingsView.swift");

    for group in &contract.groups {
        assert!(
            catalog.contains(&format!("\"{}\"", group.id)),
            "WorkspaceCommandCatalog.swift missing group rawValue {:?}",
            group.id
        );
        assert!(
            catalog.contains(&format!("\"{}\"", group.title)),
            "WorkspaceCommandCatalog.swift missing group title {:?}",
            group.title
        );
    }

    let (_, descriptor_body) = catalog
        .split_once("public static func descriptor(for id: WorkspaceCommandID)")
        .expect("WorkspaceCommandCatalog.swift must define descriptor(for:)");

    for cmd in &contract.commands {
        if cmd.in_settings {
            let case_marker = format!("case .{}:", cmd.id);
            let (_, after_case) = descriptor_body.split_once(&case_marker).unwrap_or_else(|| {
                panic!(
                    "WorkspaceCommandCatalog.swift missing `{case_marker}` for contract command `{}`",
                    cmd.id
                )
            });
            let case_block = after_case
                .split("\n        case .")
                .next()
                .unwrap_or(after_case);
            assert!(
                case_block.contains(&format!("title: \"{}\"", cmd.title)),
                "WorkspaceCommandCatalog.swift title drifted for `{}` (expected {:?})",
                cmd.id,
                cmd.title
            );
            let expected_group = match cmd.group.as_str() {
                "workspace" => "group: .workspace",
                "file" => "group: .file",
                "export_and_share" => "group: .exportAndShare",
                "find_and_replace" => "group: .findAndReplace",
                "view_and_panes" => "group: .viewAndPanes",
                "writing_tools" => "group: .writingTools",
                other => panic!("unexpected command group {other:?} in workspace_commands.json"),
            };
            assert!(
                case_block.contains(expected_group),
                "WorkspaceCommandCatalog.swift group drifted for `{}` (expected `{expected_group}`)",
                cmd.id
            );
            if let Some(key) = &cmd.key {
                let expected_key = match key.as_str() {
                    "leftArrow" => "key: .leftArrow".to_string(),
                    "rightArrow" => "key: .rightArrow".to_string(),
                    "\\" => "CommandShortcut(\"\\\\\"".to_string(),
                    other => format!("CommandShortcut(\"{other}\""),
                };
                assert!(
                    case_block.contains(&expected_key),
                    "WorkspaceCommandCatalog.swift key drifted for `{}` (expected `{expected_key}` in block:\n{case_block})",
                    cmd.id
                );
                for modifier in &cmd.modifiers {
                    if !(cmd.modifiers.len() == 1 && modifier == "command") {
                        assert!(
                            case_block.contains(&format!(".{modifier}")),
                            "WorkspaceCommandCatalog.swift modifier `.{modifier}` missing for `{}`",
                            cmd.id
                        );
                    }
                }
            } else {
                assert!(
                    case_block.contains(&format!("shortcutDisplay: \"{}\"", cmd.display)),
                    "WorkspaceCommandCatalog.swift shortcutDisplay drifted for `{}` (expected {:?})",
                    cmd.id,
                    cmd.display
                );
            }
        }

        if cmd.menu_wired {
            let wired = menu.contains(&format!("actionButton(.{},", cmd.id))
                || menu.contains(&format!("findButton(.{},", cmd.id))
                || menu.contains(&format!(".commandShortcut(.{})", cmd.id));
            assert!(
                wired,
                "WorkspaceCommands.swift does not wire contract command `{}` through WorkspaceCommandCatalog",
                cmd.id
            );
        }
    }

    for find_action in [
        ".showFindInterface",
        ".showReplaceInterface",
        ".nextMatch",
        ".previousMatch",
        ".setSearchString",
    ] {
        assert!(
            menu.contains(find_action),
            "WorkspaceCommands.swift must preserve responder-chain Find action {find_action}"
        );
    }

    let (_, after_shortcuts) = settings
        .split_once("private var shortcutsTab: some View")
        .expect("SettingsView.swift must define shortcutsTab");
    let shortcuts_block = after_shortcuts
        .split("private var diagnosticsTab: some View")
        .next()
        .unwrap_or(after_shortcuts);
    assert!(
        shortcuts_block.contains("WorkspaceCommandGroup.allCases")
            && shortcuts_block.contains("WorkspaceCommandCatalog.descriptors(in: group)"),
        "SettingsView.swift shortcutsTab must render from WorkspaceCommandCatalog"
    );
    for glyph in ['⌘', '⌥', '⇧', '⌃'] {
        assert!(
            !shortcuts_block.contains(glyph),
            "SettingsView.swift shortcutsTab must not hard-code shortcut glyph `{glyph}`"
        );
    }
}

#[test]
fn user_guide_and_website_prose_reflect_export_mermaid_and_assist_panel_manvi() {
    let user_guide = read("docs/user-guide.md");
    assert!(
        !user_guide.contains("Mermaid diagrams appear as source"),
        "docs/user-guide.md must not claim Mermaid diagrams appear as source in HTML export"
    );
    assert!(
        !user_guide.contains("authority in Settings"),
        "docs/user-guide.md must not place MANVI configuration in Settings"
    );
    for required in [
        "Export and Publish…",
        "Export as PDF…",
        "Copy as Rich Text",
        "Copy as HTML",
        "Share…",
        "MANVI settings",
        "Assist panel",
        "Gantt",
    ] {
        assert!(
            user_guide.contains(required),
            "docs/user-guide.md missing expected capability documentation: {required:?}"
        );
    }

    let website = read("website/index.html");
    for required in [
        "Export and Publish…",
        "Export as PDF…",
        "Copy as Rich Text",
        "Copy as HTML",
        "Share…",
        "MANVI settings",
    ] {
        assert!(
            website.contains(required),
            "website/index.html missing expected capability documentation: {required:?}"
        );
    }
    assert!(
        !website.contains("ER, and XY charts"),
        "website/index.html must not claim XY charts export as inline SVG"
    );
}
