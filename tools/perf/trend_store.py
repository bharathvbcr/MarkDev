#!/usr/bin/env python3
"""Append-only performance trend store, Criterion/Swift collector, and statistical comparator.

Stores per-commit JSON snapshots keyed by runner (`macos-26`, `macos-26-intel`,
`xcode-27`) and commit SHA on the `perf-data` branch, compares PR runs against
the rolling 10-commit baseline window (or the pinned `contracts/perf/baseline.json`
for offline local runs), and generates a static HTML trend dashboard.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import html
import json
import math
from pathlib import Path
import statistics
import sys
from typing import Any

SCHEMA_VERSION = 1
DEFAULT_WINDOW = 10
DEFAULT_STEP_REGRESSION_PCT = 10.0
DEFAULT_CUMULATIVE_DRIFT_PCT = 12.0
DEFAULT_ALPHA_Z = 1.96  # two-sided 95% confidence (p < 0.05)

RUST_STAGE_BENCH_MAP = {
    "stage1_parse": ("stage1_parse", "parse_10k_lines"),
    "stage2_incremental": ("stage2_incremental", "prose_shift_10k_lines"),
    "stage3_html": ("stage3_html", "export_document"),
    "stage4_highlight": ("stage4_highlight", "multi_language_batch"),
    "stage5_mermaid": ("stage5_mermaid", "all_six_diagram_types"),
}


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def _load_spec_summary(spec_results_dir: Path | None, filename: str) -> dict[str, int]:
    """Load a dynamic spec corpus summary JSON emitted by Rust spec tests."""
    empty = {"total": 0, "pass": 0, "policy_deviation": 0, "xfail": 0}
    if spec_results_dir is None:
        return empty
    path = spec_results_dir / filename
    if not path.is_file():
        return empty
    data = read_json(path)
    return {
        "total": int(data.get("total", 0)),
        "pass": int(data.get("pass", 0)),
        "policy_deviation": int(data.get("policy_deviation", 0)),
        "xfail": int(data.get("xfail", 0)),
    }


def summarize_conformance(
    conformance_dir: Path,
    spec_results_dir: Path | None = None,
) -> dict[str, Any]:
    """Summarize committed conformance ledgers and dynamic spec runs for trend tracking."""
    summary: dict[str, Any] = {
        "commonmark_gfm_obsidian": {
            "total": 0,
            "pass": 0,
            "xfail": 0,
            "by_suite": {},
        },
        "mermaid": {
            "total_diagrams": 0,
            "native_supported": 0,
            "html_supported": 0,
            "divergences": 0,
            "security_cases": 0,
        },
        "commonmark_0_31_2": _load_spec_summary(spec_results_dir, "commonmark-0.31.2.json"),
        "gfm_0_29": _load_spec_summary(spec_results_dir, "gfm-0.29.json"),
    }

    ledger_path = conformance_dir / "commonmark_gfm_obsidian.json"
    if ledger_path.is_file():
        data = read_json(ledger_path)
        cases = data.get("cases", [])
        by_suite: dict[str, dict[str, int]] = {}
        passed = 0
        xfail = 0
        for case in cases:
            suite = case.get("suite", "unknown")
            status = case.get("status", "pass")
            bucket = by_suite.setdefault(suite, {"pass": 0, "xfail": 0})
            if status == "xfail":
                xfail += 1
                bucket["xfail"] += 1
            else:
                passed += 1
                bucket["pass"] += 1
        summary["commonmark_gfm_obsidian"] = {
            "total": len(cases),
            "pass": passed,
            "xfail": xfail,
            "by_suite": by_suite,
        }

    mermaid_path = conformance_dir / "mermaid_capabilities.json"
    if mermaid_path.is_file():
        data = read_json(mermaid_path)
        diagrams = data.get("diagrams", [])
        summary["mermaid"] = {
            "total_diagrams": len(diagrams),
            "native_supported": sum(1 for d in diagrams if d.get("native_editor") == "supported"),
            "html_supported": sum(1 for d in diagrams if d.get("html_export") == "supported"),
            "divergences": sum(1 for d in diagrams if d.get("divergence") is True),
            "security_cases": len(data.get("security_cases", [])),
        }

    return summary


def _parse_criterion_metric(criterion_dir: Path, group: str, bench: str) -> dict[str, Any]:
    base = criterion_dir / group / bench / "new"
    estimates_path = base / "estimates.json"
    sample_path = base / "sample.json"
    if not estimates_path.is_file():
        raise FileNotFoundError(f"missing Criterion estimates file: {estimates_path}")

    estimates = read_json(estimates_path)
    ns_to_ms = 1e-6

    mean_ms = float(estimates["mean"]["point_estimate"]) * ns_to_ms
    median_ms = float(estimates["median"]["point_estimate"]) * ns_to_ms
    std_dev_ms = float(estimates["std_dev"]["point_estimate"]) * ns_to_ms

    samples_ms: list[float] = []
    if sample_path.is_file():
        raw_sample = read_json(sample_path)
        iters = raw_sample.get("iters", [])
        times = raw_sample.get("times", [])
        for it, tm in zip(iters, times):
            if it and float(it) > 0:
                samples_ms.append((float(tm) / float(it)) * ns_to_ms)

    if samples_ms:
        ordered = sorted(samples_ms)
        p95_idx = min(len(ordered) - 1, max(0, math.ceil(len(ordered) * 0.95) - 1))
        p95_ms = ordered[p95_idx]
        min_ms = ordered[0]
        max_ms = ordered[-1]
    else:
        p95_ms = mean_ms + 1.645 * std_dev_ms
        min_ms = max(0.0, mean_ms - std_dev_ms)
        max_ms = mean_ms + std_dev_ms

    return {
        "mean_ms": round(mean_ms, 6),
        "median_ms": round(median_ms, 6),
        "std_dev_ms": round(std_dev_ms, 6),
        "p95_ms": round(p95_ms, 6),
        "min_ms": round(min_ms, 6),
        "max_ms": round(max_ms, 6),
        "sample_count": len(samples_ms),
    }


def collect_rust_snapshot(
    criterion_dir: Path,
    conformance_dir: Path,
    runner: str,
    commit: str,
    timestamp: str | None = None,
    spec_results_dir: Path | None = None,
) -> dict[str, Any]:
    metrics: dict[str, dict[str, Any]] = {}
    for stage_name, (group, bench) in RUST_STAGE_BENCH_MAP.items():
        metrics[stage_name] = _parse_criterion_metric(criterion_dir, group, bench)

    return {
        "schema_version": SCHEMA_VERSION,
        "suite": "rust_core",
        "runner": runner,
        "commit": commit,
        "timestamp": timestamp or utc_now_iso(),
        "metrics": metrics,
        "conformance": summarize_conformance(conformance_dir, spec_results_dir=spec_results_dir),
    }


def collect_swift_snapshot(
    swift_bench_path: Path,
    runner: str,
    commit: str,
    timestamp: str | None = None,
) -> dict[str, Any]:
    raw = read_json(swift_bench_path)
    scenarios = raw.get("scenarios", {})
    if not scenarios:
        raise ValueError(f"no scenarios found in Swift benchmark JSON: {swift_bench_path}")

    metrics: dict[str, dict[str, Any]] = {}
    for name, item in sorted(scenarios.items()):
        samples = [float(x) for x in item.get("samples_ms", [])]
        std_dev = statistics.stdev(samples) if len(samples) >= 2 else 0.0
        entry: dict[str, Any] = {
            "mean_ms": round(float(item["mean_ms"]), 6),
            "median_ms": round(float(item["median_ms"]), 6),
            "std_dev_ms": round(std_dev, 6),
            "p95_ms": round(float(item["p95_ms"]), 6),
            "min_ms": round(float(item["min_ms"]), 6),
            "max_ms": round(float(item["max_ms"]), 6),
            "sample_count": len(samples),
        }
        if item.get("ratio") is not None:
            entry["ratio"] = round(float(item["ratio"]), 4)
        metrics[name] = entry

    return {
        "schema_version": SCHEMA_VERSION,
        "suite": "swift_release",
        "configuration": raw.get("configuration", "Release"),
        "abi_version": raw.get("abi_version"),
        "runner": runner,
        "commit": commit,
        "timestamp": timestamp or utc_now_iso(),
        "metrics": metrics,
    }


def collect_corpus_snapshot(
    corpus_report_path: Path,
    runner: str,
    commit: str,
    timestamp: str | None = None,
    suite: str = "corpus",
) -> dict[str, Any]:
    """Convert a `markdev-corpus` JSON report into a validated trend snapshot."""
    raw = read_json(corpus_report_path)
    summary = raw.get("summary")
    if not isinstance(summary, dict):
        raise ValueError(f"corpus report missing summary object: {corpus_report_path}")

    files_scanned = int(summary.get("files_scanned", 0))
    obsidian = summary.get("obsidian", {})
    strict_gfm = summary.get("strict_gfm", {})
    code_blocks = summary.get("code_blocks", {})
    mermaid = summary.get("mermaid", {})

    def _mode_metric(mode: dict[str, Any], stage: str) -> dict[str, Any]:
        total_ms = round(float(mode.get(f"total_{stage}_ms", 0.0)), 6)
        p95_ms = round(float(mode.get(f"p95_{stage}_ms", 0.0)), 6)
        max_ms = round(float(mode.get(f"max_{stage}_ms", 0.0)), 6)
        return {
            "mean_ms": total_ms,
            "median_ms": total_ms,
            "std_dev_ms": 0.0,
            "p95_ms": p95_ms,
            "max_ms": max_ms,
            "sample_count": files_scanned,
        }

    metrics = {
        "obsidian_parse": _mode_metric(obsidian, "parse"),
        "obsidian_html": _mode_metric(obsidian, "html"),
        "strict_gfm_parse": _mode_metric(strict_gfm, "parse"),
        "strict_gfm_html": _mode_metric(strict_gfm, "html"),
    }

    corpus_meta = {
        "files_scanned": files_scanned,
        "total_bytes": int(summary.get("total_bytes", 0)),
        "total_lines": int(summary.get("total_lines", 0)),
        "roots": [str(r.get("name", "")) for r in raw.get("roots", []) if isinstance(r, dict)],
        "errors": len(raw.get("errors", [])),
        "code_blocks": {
            "total_fenced_non_text": int(code_blocks.get("total_fenced_non_text", 0)),
            "highlighted": int(code_blocks.get("highlighted", 0)),
            "unhighlighted": int(code_blocks.get("unhighlighted", 0)),
        },
        "mermaid": {
            "total_blocks": int(mermaid.get("total_blocks", 0)),
            "rendered_svgs": int(mermaid.get("rendered_svgs", 0)),
            "unsupported_diagrams": int(mermaid.get("unsupported_diagrams", 0)),
            "fallback_banners": int(mermaid.get("fallback_banners", 0)),
            "rendered_by_kind": dict(mermaid.get("rendered_by_kind", {})),
            "fallbacks_by_error": dict(mermaid.get("fallbacks_by_error", {})),
        },
    }

    snapshot = {
        "schema_version": SCHEMA_VERSION,
        "suite": suite,
        "runner": runner,
        "commit": commit,
        "timestamp": timestamp or utc_now_iso(),
        "metrics": metrics,
        "corpus": corpus_meta,
    }
    validate_snapshot(snapshot)
    return snapshot


def validate_snapshot(snapshot: dict[str, Any]) -> None:
    if snapshot.get("schema_version") != SCHEMA_VERSION:
        raise ValueError(f"unsupported snapshot schema_version: {snapshot.get('schema_version')}")
    for field in ("suite", "runner", "commit", "timestamp", "metrics"):
        if not snapshot.get(field):
            raise ValueError(f"snapshot missing required field: {field}")
    if not isinstance(snapshot["metrics"], dict) or not snapshot["metrics"]:
        raise ValueError("snapshot metrics must be a non-empty object")
    for name, metric in snapshot["metrics"].items():
        for key in ("mean_ms", "median_ms", "std_dev_ms"):
            if key not in metric or not isinstance(metric[key], (int, float)):
                raise ValueError(f"metric {name!r} missing numeric {key}")
    corpus = snapshot.get("corpus")
    if corpus is not None:
        if not isinstance(corpus, dict):
            raise ValueError("snapshot corpus field must be an object")
        mermaid = corpus.get("mermaid")
        if not isinstance(mermaid, dict):
            raise ValueError("snapshot corpus.mermaid must be an object")
        for key in ("total_blocks", "rendered_svgs", "unsupported_diagrams", "fallback_banners"):
            if key not in mermaid or not isinstance(mermaid[key], int):
                raise ValueError(f"corpus.mermaid missing integer {key}")


def load_rolling_window(
    perf_data_dir: Path | None,
    runner: str,
    suite: str,
    window: int = DEFAULT_WINDOW,
) -> list[dict[str, Any]]:
    if perf_data_dir is None:
        return []
    runner_dir = perf_data_dir / "snapshots" / runner
    if not runner_dir.is_dir():
        return []

    records: list[dict[str, Any]] = []
    for path in sorted(runner_dir.glob("*.json")):
        try:
            snap = read_json(path)
            if snap.get("suite") == suite:
                records.append(snap)
        except Exception:
            continue
    records.sort(key=lambda r: (r.get("timestamp", ""), r.get("commit", "")))
    return records[-window:]


def _welch_z_score(
    cand_mean: float,
    cand_std: float,
    cand_n: int,
    base_mean: float,
    base_std: float,
    base_n: int,
) -> float:
    # Floor standard deviation at 1% of baseline mean to avoid division-by-zero on synthetic runs.
    eff_base_std = max(base_std, abs(base_mean) * 0.01, 1e-6)
    eff_cand_std = max(cand_std, abs(cand_mean) * 0.01, 1e-6)
    se = math.sqrt((eff_cand_std ** 2) / max(cand_n, 1) + (eff_base_std ** 2) / max(base_n, 1))
    if se <= 0:
        return 0.0
    return (cand_mean - base_mean) / se


def compare_snapshot(
    candidate: dict[str, Any],
    history: list[dict[str, Any]],
    pinned_baseline: dict[str, Any] | None = None,
    step_regression_pct: float = DEFAULT_STEP_REGRESSION_PCT,
    cumulative_drift_pct: float = DEFAULT_CUMULATIVE_DRIFT_PCT,
    alpha_z: float = DEFAULT_ALPHA_Z,
) -> dict[str, Any]:
    """Compare candidate against rolling commit window (or pinned baseline fallback)."""
    validate_snapshot(candidate)
    suite = candidate["suite"]
    source_kind = "rolling_window" if history else "pinned_baseline"

    fallback_metrics: dict[str, Any] = {}
    if pinned_baseline:
        if suite == "rust_core":
            fallback_metrics = pinned_baseline.get("rust_stages", {})
        elif suite == "swift_release":
            fallback_metrics = pinned_baseline.get("swift_release_scenarios", {})

    comparisons: list[dict[str, Any]] = []
    regressions: list[dict[str, Any]] = []

    for metric_name, cand_m in sorted(candidate["metrics"].items()):
        cand_mean = float(cand_m["mean_ms"])
        cand_median = float(cand_m["median_ms"])
        cand_std = float(cand_m.get("std_dev_ms", 0.0))
        cand_n = int(cand_m.get("sample_count", 10) or 10)

        hist_vals = [
            float(h["metrics"][metric_name]["mean_ms"])
            for h in history
            if metric_name in h.get("metrics", {})
        ]

        if hist_vals:
            window_mean = statistics.mean(hist_vals)
            window_std = statistics.stdev(hist_vals) if len(hist_vals) >= 2 else (
                float(history[-1]["metrics"][metric_name].get("std_dev_ms", 0.0))
            )
            anchor_mean = hist_vals[0]
            delta_window_pct = ((cand_mean - window_mean) / max(window_mean, 1e-9)) * 100.0
            cumulative_pct = ((cand_mean - anchor_mean) / max(anchor_mean, 1e-9)) * 100.0
            z_window = _welch_z_score(
                cand_mean, cand_std, cand_n, window_mean, window_std, len(hist_vals)
            )
            anchor_std = float(history[0]["metrics"][metric_name].get("std_dev_ms", window_std))
            anchor_n = int(history[0]["metrics"][metric_name].get("sample_count", 10) or 10)
            z_cumulative = _welch_z_score(
                cand_mean, cand_std, cand_n, anchor_mean, anchor_std, anchor_n
            )
        elif metric_name in fallback_metrics:
            ref = fallback_metrics[metric_name]
            window_mean = float(ref["mean_ms"])
            window_std = float(ref.get("std_dev_ms", window_mean * 0.05))
            anchor_mean = window_mean
            delta_window_pct = ((cand_mean - window_mean) / max(window_mean, 1e-9)) * 100.0
            cumulative_pct = delta_window_pct
            z_window = _welch_z_score(cand_mean, cand_std, cand_n, window_mean, window_std, 10)
            z_cumulative = z_window
        else:
            comparisons.append(
                {
                    "metric": metric_name,
                    "candidate_mean_ms": cand_mean,
                    "candidate_median_ms": cand_median,
                    "baseline_mean_ms": None,
                    "delta_window_pct": None,
                    "cumulative_drift_pct": None,
                    "z_score": None,
                    "status": "new",
                }
            )
            continue

        step_regressed = delta_window_pct >= step_regression_pct and z_window >= alpha_z
        drift_regressed = (
            len(hist_vals) >= 3
            and cumulative_pct >= cumulative_drift_pct
            and z_cumulative >= alpha_z
        )
        regressed = step_regressed or drift_regressed
        status = "regression" if regressed else "ok"

        row = {
            "metric": metric_name,
            "candidate_mean_ms": round(cand_mean, 4),
            "candidate_median_ms": round(cand_median, 4),
            "baseline_mean_ms": round(window_mean, 4),
            "window_start_mean_ms": round(anchor_mean, 4),
            "delta_window_pct": round(delta_window_pct, 2),
            "cumulative_drift_pct": round(cumulative_pct, 2),
            "z_score": round(max(z_window, z_cumulative), 2),
            "status": status,
        }
        comparisons.append(row)
        if regressed:
            regressions.append(row)

    return {
        "schema_version": SCHEMA_VERSION,
        "suite": suite,
        "runner": candidate["runner"],
        "commit": candidate["commit"],
        "baseline_source": source_kind,
        "window_size": len(history),
        "has_regression": bool(regressions),
        "regressions": regressions,
        "comparisons": comparisons,
        "conformance": candidate.get("conformance"),
    }


def format_comparison_markdown(report: dict[str, Any]) -> str:
    lines = [
        f"### Performance Trend Report ({report['suite']} / `{report['runner']}`)",
        "",
        f"- Commit: `{report['commit']}`",
        f"- Baseline: `{report['baseline_source']}` (window: {report['window_size']} commits)",
        f"- Status: **{'REGRESSION DETECTED' if report['has_regression'] else 'PASS'}**",
        "",
        "| Metric | Candidate Mean | Window Mean | vs Window | Cumulative Drift | Z-score | Status |",
        "| --- | ---: | ---: | ---: | ---: | ---: | --- |",
    ]
    for row in report["comparisons"]:
        base = "—" if row["baseline_mean_ms"] is None else f"{row['baseline_mean_ms']:.3f} ms"
        delta = "—" if row["delta_window_pct"] is None else f"{row['delta_window_pct']:+.2f}%"
        drift = (
            "—" if row["cumulative_drift_pct"] is None else f"{row['cumulative_drift_pct']:+.2f}%"
        )
        z = "—" if row["z_score"] is None else f"{row['z_score']:.2f}"
        badge = "REGRESSION" if row["status"] == "regression" else row["status"].upper()
        lines.append(
            f"| `{row['metric']}` | {row['candidate_mean_ms']:.3f} ms | {base} | {delta} | {drift} | {z} | {badge} |"
        )

    conformance = report.get("conformance")
    if conformance:
        cmo = conformance.get("commonmark_gfm_obsidian", {})
        mmd = conformance.get("mermaid", {})
        cm_spec = conformance.get("commonmark_0_31_2", {})
        gfm_spec = conformance.get("gfm_0_29", {})
        spec_parts = []
        if cm_spec.get("total", 0):
            spec_parts.append(
                f"CommonMark 0.31.2 `{cm_spec.get('pass', 0)} pass / "
                f"{cm_spec.get('policy_deviation', 0)} policy / "
                f"{cm_spec.get('xfail', 0)} xfail` ({cm_spec.get('total', 0)} total)"
            )
        if gfm_spec.get("total", 0):
            spec_parts.append(
                f"GFM 0.29 `{gfm_spec.get('pass', 0)} pass / "
                f"{gfm_spec.get('policy_deviation', 0)} policy / "
                f"{gfm_spec.get('xfail', 0)} xfail` ({gfm_spec.get('total', 0)} total)"
            )
        spec_suffix = (" · " + " · ".join(spec_parts)) if spec_parts else ""
        lines.extend(
            [
                "",
                "**Conformance Ledger Snapshot**: "
                f"CommonMark/GFM/Obsidian `{cmo.get('pass', 0)} pass / {cmo.get('xfail', 0)} xfail` · "
                f"Mermaid `{mmd.get('native_supported', 0)} native / {mmd.get('html_supported', 0)} html / "
                f"{mmd.get('divergences', 0)} divergences`{spec_suffix}",
            ]
        )

    return "\n".join(lines) + "\n"


def render_dashboard_html(perf_data_dir: Path) -> str:
    index_path = perf_data_dir / "index.json"
    entries: list[dict[str, Any]] = read_json(index_path).get("entries", []) if index_path.is_file() else []

    rows_html = []
    for entry in reversed(entries[-50:]):
        metrics_str = ", ".join(
            f"{html.escape(k)}: {v['median_ms']:.3f}ms"
            for k, v in sorted(entry.get("metrics", {}).items())
        )
        corpus = entry.get("corpus")
        if isinstance(corpus, dict):
            mmd = corpus.get("mermaid", {})
            files_scanned = corpus.get("files_scanned", 0)
            roots = ", ".join(corpus.get("roots", []))
            roots_label = f" ({html.escape(roots)})" if roots else ""
            corpus_str = (
                f"{files_scanned} files{roots_label} · "
                f"Mermaid: {mmd.get('rendered_svgs', 0)} pass / "
                f"{mmd.get('fallback_banners', 0)} fallback / "
                f"{mmd.get('unsupported_diagrams', 0)} unsupported "
                f"({mmd.get('total_blocks', 0)} total)"
            )
        else:
            corpus_str = "—"
        rows_html.append(
            "<tr>"
            f"<td>{html.escape(str(entry.get('timestamp', '')))}</td>"
            f"<td><code>{html.escape(str(entry.get('commit', ''))[:10])}</code></td>"
            f"<td>{html.escape(str(entry.get('runner', '')))}</td>"
            f"<td>{html.escape(str(entry.get('suite', '')))}</td>"
            f"<td>{metrics_str}</td>"
            f"<td>{corpus_str}</td>"
            "</tr>"
        )

    return (
        "<!doctype html>\n"
        "<html lang=\"en\">\n"
        "<head>\n"
        "  <meta charset=\"utf-8\">\n"
        "  <title>MarkDev Performance & Conformance Trend Dashboard</title>\n"
        "  <style>\n"
        "    body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 2rem; color: #111; }\n"
        "    table { border-collapse: collapse; width: 100%; font-size: 0.9rem; }\n"
        "    th, td { border: 1px solid #ddd; padding: 0.5rem 0.75rem; text-align: left; }\n"
        "    th { background: #f5f5f5; }\n"
        "    code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }\n"
        "  </style>\n"
        "</head>\n"
        "<body>\n"
        "  <h1>MarkDev Performance &amp; Conformance Trend Dashboard</h1>\n"
        f"  <p>Total recorded snapshots: <strong>{len(entries)}</strong></p>\n"
        "  <table>\n"
        "    <thead><tr><th>Timestamp</th><th>Commit</th><th>Runner</th><th>Suite</th><th>Medians</th><th>Corpus / Mermaid</th></tr></thead>\n"
        "    <tbody>\n"
        + "\n".join(rows_html)
        + "\n    </tbody>\n"
        "  </table>\n"
        "</body>\n"
        "</html>\n"
    )


def append_snapshot(perf_data_dir: Path, snapshot: dict[str, Any]) -> Path:
    validate_snapshot(snapshot)
    runner = snapshot["runner"]
    ts_slug = snapshot["timestamp"].replace(":", "").replace("-", "")
    sha_short = snapshot["commit"][:12]
    suite = snapshot["suite"]
    rel_path = Path("snapshots") / runner / f"{ts_slug}_{sha_short}_{suite}.json"
    out_path = perf_data_dir / rel_path
    write_json(out_path, snapshot)

    index_path = perf_data_dir / "index.json"
    index = read_json(index_path) if index_path.is_file() else {"schema_version": SCHEMA_VERSION, "entries": []}
    entries = index.setdefault("entries", [])
    entry: dict[str, Any] = {
        "timestamp": snapshot["timestamp"],
        "commit": snapshot["commit"],
        "runner": runner,
        "suite": suite,
        "path": rel_path.as_posix(),
        "metrics": {
            k: {"mean_ms": v["mean_ms"], "median_ms": v["median_ms"]}
            for k, v in snapshot["metrics"].items()
        },
        "conformance": snapshot.get("conformance"),
    }
    if snapshot.get("corpus") is not None:
        entry["corpus"] = snapshot["corpus"]
    entries.append(entry)
    entries.sort(key=lambda e: (e["timestamp"], e["commit"], e["runner"], e["suite"]))
    write_json(index_path, index)

    dashboard_path = perf_data_dir / "dashboard" / "index.html"
    dashboard_path.parent.mkdir(parents=True, exist_ok=True)
    dashboard_path.write_text(render_dashboard_html(perf_data_dir), encoding="utf-8")
    return out_path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="MarkDev performance trend store CLI")
    sub = parser.add_subparsers(dest="command", required=True)

    p_rust = sub.add_parser("collect-rust", help="Collect Criterion JSON and conformance counts")
    p_rust.add_argument("--criterion-dir", type=Path, required=True)
    p_rust.add_argument("--conformance-dir", type=Path, required=True)
    p_rust.add_argument("--spec-results-dir", type=Path, default=None)
    p_rust.add_argument("--runner", required=True)
    p_rust.add_argument("--commit", required=True)
    p_rust.add_argument("--output", type=Path, required=True)

    p_swift = sub.add_parser("collect-swift", help="Collect Release MarkDevBench JSON")
    p_swift.add_argument("--input", type=Path, required=True)
    p_swift.add_argument("--runner", required=True)
    p_swift.add_argument("--commit", required=True)
    p_swift.add_argument("--output", type=Path, required=True)

    p_corpus = sub.add_parser("collect-corpus", help="Collect markdev-corpus JSON report")
    p_corpus.add_argument("--input", type=Path, required=True)
    p_corpus.add_argument("--runner", required=True)
    p_corpus.add_argument("--commit", required=True)
    p_corpus.add_argument("--suite", default="corpus")
    p_corpus.add_argument("--output", type=Path, required=True)

    p_cmp = sub.add_parser("compare", help="Compare snapshot against rolling window or baseline")
    p_cmp.add_argument("--candidate", type=Path, required=True)
    p_cmp.add_argument("--perf-data-dir", type=Path, default=None)
    p_cmp.add_argument("--baseline", type=Path, default=None)
    p_cmp.add_argument("--window", type=int, default=DEFAULT_WINDOW)
    p_cmp.add_argument("--step-threshold-pct", type=float, default=DEFAULT_STEP_REGRESSION_PCT)
    p_cmp.add_argument("--cumulative-threshold-pct", type=float, default=DEFAULT_CUMULATIVE_DRIFT_PCT)
    p_cmp.add_argument("--markdown-out", type=Path, default=None)
    p_cmp.add_argument("--json-out", type=Path, default=None)
    p_cmp.add_argument("--fail-on-regression", action="store_true")

    p_app = sub.add_parser("append", help="Append validated snapshot to perf-data directory")
    p_app.add_argument("--perf-data-dir", type=Path, required=True)
    p_app.add_argument("--snapshot", type=Path, required=True)

    args = parser.parse_args(argv)

    if args.command == "collect-rust":
        snap = collect_rust_snapshot(
            args.criterion_dir,
            args.conformance_dir,
            args.runner,
            args.commit,
            spec_results_dir=args.spec_results_dir,
        )
        write_json(args.output, snap)
        print(f"wrote Rust snapshot to {args.output}")
        return 0

    if args.command == "collect-swift":
        snap = collect_swift_snapshot(args.input, args.runner, args.commit)
        write_json(args.output, snap)
        print(f"wrote Swift snapshot to {args.output}")
        return 0

    if args.command == "collect-corpus":
        snap = collect_corpus_snapshot(args.input, args.runner, args.commit, suite=args.suite)
        write_json(args.output, snap)
        print(f"wrote Corpus snapshot to {args.output}")
        return 0

    if args.command == "compare":
        candidate = read_json(args.candidate)
        history = load_rolling_window(
            args.perf_data_dir, candidate["runner"], candidate["suite"], window=args.window
        )
        pinned = read_json(args.baseline) if args.baseline and args.baseline.is_file() else None
        report = compare_snapshot(
            candidate,
            history,
            pinned_baseline=pinned,
            step_regression_pct=args.step_threshold_pct,
            cumulative_drift_pct=args.cumulative_threshold_pct,
        )
        md = format_comparison_markdown(report)
        print(md)
        if args.markdown_out:
            args.markdown_out.parent.mkdir(parents=True, exist_ok=True)
            args.markdown_out.write_text(md, encoding="utf-8")
        if args.json_out:
            write_json(args.json_out, report)
        if args.fail_on_regression and report["has_regression"]:
            return 1
        return 0

    if args.command == "append":
        snap = read_json(args.snapshot)
        out = append_snapshot(args.perf_data_dir, snap)
        print(f"appended snapshot to {out}")
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
