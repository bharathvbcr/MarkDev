#!/usr/bin/env python3
"""Synchronize managed documentation blocks from committed conformance and perf contracts.

Usage:
    python3 tools/docs/sync_contracts.py          # rewrite managed blocks in place
    python3 tools/docs/sync_contracts.py --check  # fail if any managed block has drifted
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import sys

REPO_ROOT = Path(__file__).resolve().parents[2]
MERMAID_LEDGER_PATH = REPO_ROOT / "contracts/conformance/mermaid_capabilities.json"
COMMANDS_CONTRACT_PATH = REPO_ROOT / "contracts/conformance/workspace_commands.json"
BASELINE_PATH = REPO_ROOT / "contracts/perf/baseline.json"


def _oxford_join(items: list[str]) -> str:
    if not items:
        return ""
    if len(items) == 1:
        return items[0]
    if len(items) == 2:
        return f"{items[0]} and {items[1]}"
    return ", ".join(items[:-1]) + f", and {items[-1]}"


def render_markdown_support_table(mermaid_ledger: dict) -> str:
    diagrams = mermaid_ledger["diagrams"]
    native_labels = [d["label"] for d in diagrams if d["native_editor"] == "supported"]
    html_labels = [d["label"] for d in diagrams if d["html_export"] == "supported"]

    mermaid_cell = (
        f"Supported {_oxford_join(native_labels)} rendered natively; "
        f"{_oxford_join(html_labels)} diagrams rendered as zero-JavaScript sanitized inline SVG "
        "in HTML export; unsupported or malformed input stays visible as a fallback notice with "
        "preserved source"
    )

    rows = [
        ("Headings, emphasis, lists, quotes, rules, links", "Native styling with source preserved"),
        ("GFM tables", "Drawn cell grids with column alignment; source reveals as a table"),
        (
            "Task lists",
            "Checkboxes that update `- [ ]` / `- [x]` with undo; Obsidian statuses such as `[/]` and `[-]` draw as done and untick to `[ ]`",
        ),
        ("Footnotes", "Superscript references and navigation"),
        ("Wikilinks", "Note targets, heading and `^block` anchors, and display aliases"),
        ("Math", "Inline/display math and supported LaTeX forms, rendered through SwiftMath"),
        ("Mermaid", mermaid_cell),
        (
            "Code fences",
            "Native highlighting for supported Rust, Swift, JavaScript, TypeScript, TSX, Python, Go, JSON, HTML, CSS, YAML, and Bash grammars",
        ),
        ("Frontmatter", "Structured YAML/TOML display; note indexing extracts supported metadata"),
        (
            "Callouts",
            "GitHub alerts and every Obsidian callout type, custom titles, and `+`/`-` folding",
        ),
        (
            "Definition lists, highlights, tags",
            "Selected Markdown extensions with source-preserving styling",
        ),
        (
            "Local images",
            "Supported raster, SVG, and PDF inputs under validation and size limits, including Obsidian `![[picture.png]]` embeds and `\\|300` sizes",
        ),
        (
            "HTML",
            "A native subset including tables, headings, formatted runs, and local image layouts; not an embedded browser",
        ),
    ]

    lines = ["| Content | What to expect |", "| --- | --- |"]
    for content, expectation in rows:
        lines.append(f"| {content} | {expectation} |")
    return "\n".join(lines)


def render_website_mermaid_feature(mermaid_ledger: dict) -> str:
    diagrams = mermaid_ledger["diagrams"]
    html_labels = [d["label"] for d in diagrams if d["html_export"] == "supported"]
    native_only_labels = [
        d["label"]
        for d in diagrams
        if d["native_editor"] == "supported" and d["html_export"] != "supported"
    ]
    base = (
        f"Math, Mermaid diagrams ({_oxford_join(html_labels)}), tables, and local images "
        "render natively and export as zero-JavaScript inline SVG"
    )
    if native_only_labels:
        return f"<p>{base}; {_oxford_join(native_only_labels)} render in native preview only.</p>"
    return f"<p>{base}.</p>"


def render_performance_budgets_table(baseline: dict) -> str:
    lines = [
        "| Subsystem | Measurement Target | Enforced Gate | Enforced In | Historical Local Sample |",
        "|---|---|---|---|---|",
    ]
    for gate in baseline["gates"]:
        lines.append(
            f"| **{gate['subsystem']}** | {gate['measurement_target']} | "
            f"{gate['enforced_gate']} | {gate['enforced_in']} | {gate['historical_sample']} |"
        )
    return "\n".join(lines)


def render_performance_fixture_description(baseline: dict) -> str:
    fixture = baseline["fixture"]
    constructs = _oxford_join(fixture["constructs"])
    excluded_items = fixture.get("excluded_constructs", [])
    base = (
        f"The Rust parser benchmark parses a synthetic {fixture['lines']:,}-line Markdown document "
        f"(`{fixture['name']}`) containing {constructs}"
    )
    if excluded_items:
        excluded = _oxford_join(excluded_items)
        return f"{base} (it intentionally omits {excluded}, which are covered by dedicated fixtures)."
    return f"{base}."


def render_readme_performance_table(baseline: dict) -> str:
    lines = [
        "| Measurement | Target Budget | Enforced Gate |",
        "| --- | --- | --- |",
    ]
    for gate in baseline["gates"]:
        label = gate.get("readme_label")
        if not label:
            continue
        lines.append(f"| **{label}** | {gate['target_budget']} | {gate['enforced_gate']} |")
    return "\n".join(lines)


def render_user_guide_shortcuts_table(commands_contract: dict) -> str:
    lines = [
        "| Shortcut | Action |",
        "| --- | --- |",
    ]
    for cmd in commands_contract["commands"]:
        if not cmd.get("in_user_guide", False):
            continue
        shortcut = cmd.get("user_guide_shortcut") or f"`{cmd['display']}`"
        action = cmd.get("user_guide_action") or cmd["title"]
        lines.append(f"| {shortcut} | {action} |")
    return "\n".join(lines)


def render_readme_shortcuts_table(commands_contract: dict) -> str:
    lines = [
        "| Shortcut | Action |",
        "| --- | --- |",
    ]
    for cmd in commands_contract["commands"]:
        if not cmd.get("in_readme", False):
            continue
        shortcut = cmd.get("readme_shortcut") or f"`{cmd['spaced_display']}`"
        action = cmd.get("readme_action") or cmd["title"]
        lines.append(f"| {shortcut} | {action} |")
    return "\n".join(lines)


def render_website_mermaid_html_export(mermaid_ledger: dict) -> str:
    html_labels = [
        d["label"]
        for d in mermaid_ledger["diagrams"]
        if d["html_export"] == "supported"
    ]
    return _oxford_join(html_labels)


def replace_managed_block(content: str, block_name: str, rendered: str) -> str:
    start_marker = f"<!-- BEGIN GENERATED: {block_name} -->"
    end_marker = f"<!-- END GENERATED: {block_name} -->"
    pattern = re.compile(
        rf"{re.escape(start_marker)}\n.*?\n{re.escape(end_marker)}",
        re.DOTALL,
    )
    replacement = f"{start_marker}\n{rendered}\n{end_marker}"
    new_content, count = pattern.subn(replacement, content, count=1)
    if count != 1:
        raise ValueError(f"missing or duplicate managed block markers for `{block_name}`")
    return new_content


def sync_all(check: bool = False) -> int:
    mermaid_ledger = json.loads(MERMAID_LEDGER_PATH.read_text(encoding="utf-8"))
    commands_contract = json.loads(COMMANDS_CONTRACT_PATH.read_text(encoding="utf-8"))
    baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))

    targets: list[tuple[Path, list[tuple[str, str]]]] = [
        (
            REPO_ROOT / "docs/markdown-support.md",
            [("markdown-support-table", render_markdown_support_table(mermaid_ledger))],
        ),
        (
            REPO_ROOT / "docs/user-guide.md",
            [
                (
                    "user-guide-shortcuts-table",
                    render_user_guide_shortcuts_table(commands_contract),
                )
            ],
        ),
        (
            REPO_ROOT / "docs/performance.md",
            [
                ("performance-budgets-table", render_performance_budgets_table(baseline)),
                (
                    "performance-fixture-description",
                    render_performance_fixture_description(baseline),
                ),
            ],
        ),
        (
            REPO_ROOT / "README.md",
            [
                ("readme-performance-table", render_readme_performance_table(baseline)),
                ("readme-shortcuts-table", render_readme_shortcuts_table(commands_contract)),
            ],
        ),
        (
            REPO_ROOT / "website/index.html",
            [
                (
                    "website-mermaid-html-export",
                    render_website_mermaid_html_export(mermaid_ledger),
                )
            ],
        ),
        (
            REPO_ROOT / "website/index.html",
            [("website-mermaid-feature", render_website_mermaid_feature(mermaid_ledger))],
        ),
    ]

    drifted: list[str] = []
    for path, blocks in targets:
        original = path.read_text(encoding="utf-8")
        updated = original
        for name, rendered in blocks:
            updated = replace_managed_block(updated, name, rendered)
        if updated != original:
            rel = path.relative_to(REPO_ROOT).as_posix()
            if check:
                drifted.append(rel)
            else:
                path.write_text(updated, encoding="utf-8")
                print(f"synced {rel}")

    if check:
        if drifted:
            print(
                "documentation drift detected in: "
                + ", ".join(drifted)
                + " — run `just sync-docs` to regenerate",
                file=sys.stderr,
            )
            return 1
        print("all managed documentation blocks match committed contracts")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Sync managed Markdown documentation blocks")
    parser.add_argument("--check", action="store_true", help="Exit non-zero if docs are out of sync")
    args = parser.parse_args(argv)
    return sync_all(check=args.check)


if __name__ == "__main__":
    raise SystemExit(main())
