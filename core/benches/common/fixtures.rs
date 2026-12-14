//! Shared synthetic and sanitized real-world-shaped Markdown corpora for
//! Criterion benchmarks.

/// 10,000-line mixed Markdown fixture with headings, inline formatting,
/// wikilinks, tags, highlights, task lists, links, code fences, callouts,
/// math, and periodic GFM tables.
pub fn mixed_10k_lines() -> String {
    let mut out: Vec<String> = Vec::with_capacity(10_000);
    let mut i = 0usize;
    while out.len() < 10_000 {
        out.push(format!("## Section {i}"));
        out.push(String::new());
        out.push(format!(
            "Plain prose paragraph in section {i} for shift benchmarking without inline delimiters."
        ));
        out.push(String::new());
        out.push(format!(
            "Body with **bold**, *italic*, `code`, $x_{i} + y$, and [[Wiki Link {i}]]."
        ));
        out.push(format!(
            "Tagged #section{i} and ==highlighted== for good measure."
        ));
        out.push(String::new());
        out.push(format!("- [ ] task {i}"));
        out.push(format!("- item with [a link](https://example.com/{i})"));
        out.push(String::new());
        out.push("```swift".to_string());
        out.push(format!("let value{i} = {i};"));
        out.push("```".to_string());
        out.push(String::new());
        out.push("> [!NOTE]".to_string());
        out.push(format!("> A callout in section {i}."));
        out.push(String::new());
        if i.is_multiple_of(10) {
            out.push("| Metric | Target | Notes |".to_string());
            out.push("| :--- | :---: | ---: |".to_string());
            out.push(format!("| parse_{i} | **ok** | `v{i}` |"));
            out.push(format!("| shift_{i} | fast | section {i} |"));
            out.push(String::new());
        }
        i += 1;
    }
    out.truncate(10_000);
    out.join("\n")
}

/// A single 10,000-row GFM table with column alignments, inline formatting,
/// and periodic links.
pub fn gfm_table_10k_rows() -> String {
    let mut out = String::with_capacity(10_000 * 64);
    out.push_str("# Large GFM Table\n\n");
    out.push_str("| ID | Component | Status | Notes |\n");
    out.push_str("| :--- | :--- | :---: | ---: |\n");
    for row in 0..10_000usize {
        if row.is_multiple_of(20) {
            out.push_str(&format!(
                "| {row:05} | `core/module_{row}` | **ready** | See [spec](https://example.com/spec/{row}) |\n"
            ));
        } else {
            out.push_str(&format!(
                "| {row:05} | `core/module_{row}` | ok | Row {row} benchmark cell text |\n"
            ));
        }
    }
    out.push_str("\nTrailing summary paragraph.\n");
    out
}

/// Multi-table document: 50 GFM tables of 40 rows each interleaved with
/// headings, prose, and code blocks.
pub fn multi_table_doc() -> String {
    let mut out = String::with_capacity(200_000);
    out.push_str("# Multi-Table Architecture Matrix\n\n");
    for t in 0..50usize {
        out.push_str(&format!("## Subsystem Table {t}\n\n"));
        out.push_str(&format!(
            "Overview paragraph for subsystem {t} with **bold** terms and `inline_code`.\n\n"
        ));
        out.push_str("| Key | Owner | Budget | Reference |\n");
        out.push_str("| :--- | :--- | :---: | ---: |\n");
        for r in 0..40usize {
            out.push_str(&format!(
                "| k_{t}_{r} | team_{} | `{}ms` | [doc](https://example.com/t/{t}/r/{r}) |\n",
                r % 5,
                (r % 15) + 1
            ));
        }
        out.push('\n');
    }
    out
}

/// Sanitized link-dense release changelog modeled on `GitPulse/CHANGELOG.md`
/// (~5,700 lines, Keep a Changelog structure with bold lead-ins, inline code
/// identifiers, links, and multi-line list items).
pub fn sanitized_release_changelog() -> String {
    let mut out = String::with_capacity(480_000);
    out.push_str("# Changelog\n\n");
    out.push_str("All notable changes to the workspace are documented here.\n\n");
    out.push_str(
        "The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and\n\
         this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).\n\n",
    );
    out.push_str(
        "Isolated editorial summary paragraph with **bold** highlights and `inline_code` tokens.\n\n",
    );

    let sections = ["Added", "Changed", "Fixed", "Security"];
    for rel in 0..95usize {
        let minor = rel / 10;
        let patch = rel % 10;
        out.push_str(&format!(
            "## [0.{minor}.{patch}] - 2026-01-{:02}\n\n",
            (rel % 28) + 1
        ));
        for (s_idx, heading) in sections.iter().enumerate() {
            out.push_str(&format!("### {heading}\n\n"));
            for item in 0..4usize {
                let id = rel * 16 + s_idx * 4 + item;
                out.push_str(&format!(
                    "- **Subsystem update {id} improves incremental throughput.** Updated `module_{id}::process_batch` \
                     and `handler_{id}` in [PR #{id}](https://example.com/org/repo/pull/{id}) alongside \
                     [`commit_{id:07x}`](https://example.com/org/repo/commit/{id:07x}) to keep latency predictable.\n\
                       Verified across `arm64` and `x86_64` profiles with zero schema drift in `config_{id}.json`.\n\n"
                ));
            }
        }
    }
    out
}

/// Sanitized framework-style link-dense changelog modeled on
/// `GitPulse/src-tauri/framework/tauri/CHANGELOG.md` (~4,400 lines, commit hash
/// links, PR links, contributor links, dense inline code, and `<kbd>` tags).
pub fn sanitized_framework_changelog() -> String {
    let mut out = String::with_capacity(480_000);
    out.push_str("# Framework Changelog\n\n");
    out.push_str(
        "Isolated release notes overview with **highlights**, `API::method`, and [guide](https://example.com/guide).\n\n",
    );

    for rel in 0..80usize {
        out.push_str(&format!("## [2.{rel}.0]\n\n"));
        out.push_str("### New Features\n\n");
        for item in 0..16usize {
            let id = rel * 32 + item;
            out.push_str(&format!(
                "- [`{id:09x}`](https://example.com/framework/repo/commit/{id:09x}) \
                 ([#{pr}](https://example.com/framework/repo/pull/{pr}) by [@dev{dev}](https://example.com/dev{dev})) \
                 Add `Builder::option_{id}`, `Handle::method_{id}`, and `Config::field_{id}` \
                 with <kbd>Cmd</kbd>+<kbd>K</kbd> shortcut support and [platform docs](https://example.com/docs/api/{id}).\n",
                pr = 10_000 + id,
                dev = id % 24,
            ));
        }
        out.push_str("\n### Bug Fixes\n\n");
        for item in 0..16usize {
            let id = rel * 32 + 16 + item;
            out.push_str(&format!(
                "- [`{id:09x}`](https://example.com/framework/repo/commit/{id:09x}) \
                 ([#{pr}](https://example.com/framework/repo/pull/{pr}) by [@dev{dev}](https://example.com/dev{dev})) \
                 Fix `Runtime::dispatch_{id}` edge case when `window_state_{id}` is updated during focus transitions.\n",
                pr = 10_000 + id,
                dev = id % 24,
            ));
        }
        out.push('\n');
    }
    out
}
