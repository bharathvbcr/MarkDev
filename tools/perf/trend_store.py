#!/usr/bin/env python3
"""Append-only performance trend store, Criterion/Swift collector, and statistical comparator.

Stores per-commit JSON snapshots keyed by runner (`macos-26`, `macos-26-intel`,
`xcode-27`) and commit SHA on the `perf-data` branch, compares a run against the
measured runs pinned in `contracts/perf/baseline.json` followed by the recorded
history (the last 10 of them), and generates a static HTML trend dashboard.

`compare --fail-on-regression` and what each exit code means:

    0  every metric was compared and none is a confirmed regression
    1  at least one confirmed regression
    2  the comparison could not run (bad arguments, unreadable input or history)
    3  a metric was not measured, or disappeared from the candidate
    4  a metric has no trustworthy baseline, so nothing vouches for it

With `--repeat-command`, a comparison that would exit 1 measures once more first
and exits 1 only if the same metric regressed in both runs. The codes above then
describe the two runs together, and 2 also covers a repeat that did not run.

With `--control-command` too, a regression that the repeat confirmed is measured
against the previous commit on the same machine, in alternation. It is dropped
only if the previous commit is as slow there; if that cannot be shown, it stands.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import html
import json
import math
from pathlib import Path
import shlex
import statistics
import subprocess
import sys
from typing import Any

SCHEMA_VERSION = 1
DEFAULT_WINDOW = 10
DEFAULT_STEP_REGRESSION_PCT = 10.0
DEFAULT_CUMULATIVE_DRIFT_PCT = 12.0
DEFAULT_ALPHA_Z = 1.96  # two-sided 95% confidence (p < 0.05)

# A typical sample this many percent slower is a regression however noisy the run
# is. Thirteen CI runs of identical highlighter code (stage4_highlight, macos-26,
# 2026-12-19..21) reached at most +90%, so tripling is well outside runner noise.
GROSS_REGRESSION_PCT = 200.0
# Run-to-run spread to assume until three baseline runs exist to measure it. The
# same thirteen runs spread by 9-30% of the median across the five Rust stages.
ASSUMED_RUN_SPREAD = 0.15
MIN_RUNS_FOR_SPREAD = 3
# Runners where sub-3x slowdowns are never failed, even with a control run.
GROSS_ONLY_RUNNERS: frozenset[str] = frozenset()
# Runners too uneven for a single-machine rolling comparison alone: sub-3x
# regressions fail only after same-machine alternating control verification
# against HEAD~1 (`--control-command`). Without a control command, only a gross
# regression (>= GROSS_REGRESSION_PCT, 3x slower) fails. Budgets and tests still
# fail there, a timing budget of `just test-core-perf` only after its own
# comparison with the previous commit.
CONTROL_VERIFIED_RUNNERS = frozenset({"macos-26-intel"})
# Corpus totals are only comparable while the corpus stays about the same size.
CORPUS_SIZE_TOLERANCE = 0.02

# A repeat takes seconds, or a few minutes if it has to be rebuilt first.
REPEAT_TIMEOUT_SECONDS = 600.0
# The control has to build the previous commit from scratch first.
CONTROL_TIMEOUT_SECONDS = 1500.0
# Unchanged code varied by up to 45% between two runs of one Intel job (run
# 51471134691), so one run of each commit cannot settle anything.
CONTROL_ROUNDS = 3

EXIT_PASS = 0
EXIT_REGRESSION = 1
EXIT_COULD_NOT_RUN = 2
EXIT_NOT_MEASURED = 3
EXIT_NO_BASELINE = 4

# Report verdicts from most to least severe: exit code, headline.
VERDICTS = {
    "regression": (EXIT_REGRESSION, "REGRESSION DETECTED"),
    "not_measured": (EXIT_NOT_MEASURED, "INCOMPLETE: some metrics were not measured"),
    "no_baseline": (EXIT_NO_BASELINE, "NOT VERIFIED: some metrics have no trustworthy baseline"),
    "unconfirmed": (EXIT_PASS, "NO CONFIRMED REGRESSION: some metrics were slower but within noise"),
    "pass": (EXIT_PASS, "PASS"),
    # Only a repeated benchmark can end in these two (see `settle_with_repeat`).
    "not_repeated": (
        EXIT_COULD_NOT_RUN,
        "REPEAT COULD NOT RUN: the regression is neither confirmed nor cleared",
    ),
    "not_confirmed": (
        EXIT_PASS,
        "REGRESSION NOT CONFIRMED: slower in only one of two runs",
    ),
    # Only a comparison with the previous commit can end in this one.
    "slow_machine": (
        EXIT_PASS,
        "REGRESSION NOT CONFIRMED: the previous commit is as slow on this machine",
    ),
}
ROW_BADGES = {
    "ok": "OK",
    "regression": "REGRESSION",
    "unconfirmed": "SLOWER, UNCONFIRMED",
    "not_measured": "NOT MEASURED",
    "missing": "MISSING",
    "no_baseline": "NO BASELINE",
}

# Where contracts/perf/baseline.json lists the metrics each suite must report.
SUITE_CONTRACT_KEYS = {
    "rust_core": "rust_stages",
    "swift_release": "swift_release_scenarios",
}

RUST_STAGE_BENCH_MAP = {
    "stage1_parse": ("stage1_parse", "parse_10k_lines"),
    "stage2_incremental": ("stage2_incremental", "prose_shift_10k_lines"),
    "stage3_html": ("stage3_html", "export_document"),
    "stage4_highlight": ("stage4_highlight", "multi_language_batch"),
    "stage5_mermaid": ("stage5_mermaid", "all_six_diagram_types"),
}


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def read_json(path: Path) -> Any:
    # json.loads keeps the last of two equal keys, which would hide a benchmark
    # that reported the same scenario twice.
    try:
        return json.loads(
            path.read_text(encoding="utf-8"), object_pairs_hook=_reject_duplicate_keys
        )
    except ValueError as error:
        raise ValueError(f"{path}: {error}") from error


def write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    text = json.dumps(payload, indent=2, sort_keys=True, allow_nan=False)
    path.write_text(text + "\n", encoding="utf-8")


def _is_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _duration(value: Any) -> float | None:
    """`value` as a duration, or None: zero, negative and non-finite are not timings."""
    return float(value) if _is_number(value) and value > 0 else None


def unmeasured_reason(metric: dict[str, Any]) -> str | None:
    """Why this metric holds no usable timing, or None when it does."""
    if metric.get("not_measured"):
        return str(metric["not_measured"])
    for key in ("median_ms", "mean_ms"):
        if _duration(metric.get(key)) is None:
            zeros = metric.get("zero_samples")
            detail = f" ({zeros} of {metric.get('sample_count')} samples are 0 ms)" if zeros else ""
            return f"{key} is {metric.get(key)}, which is not a duration{detail}"
    return None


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
        # Without the samples these were not observed; do not estimate them.
        p95_ms = min_ms = max_ms = None

    return {
        "mean_ms": round(mean_ms, 6),
        "median_ms": round(median_ms, 6),
        "std_dev_ms": round(std_dev_ms, 6),
        "p95_ms": None if p95_ms is None else round(p95_ms, 6),
        "min_ms": None if min_ms is None else round(min_ms, 6),
        "max_ms": None if max_ms is None else round(max_ms, 6),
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


def _swift_metric(item: dict[str, Any]) -> dict[str, Any]:
    samples = item.get("samples_ms") or []
    usable = bool(samples) and all(_is_number(x) for x in samples)
    entry: dict[str, Any] = {
        key: round(float(item[key]), 6) if usable and _is_number(item.get(key)) else None
        for key in ("mean_ms", "median_ms", "p95_ms", "min_ms", "max_ms")
    }
    entry["std_dev_ms"] = (
        round(statistics.stdev(samples), 6) if usable and len(samples) >= 2 else 0.0
    )
    entry["sample_count"] = len(samples)
    zeros = sum(1 for x in samples if _is_number(x) and x <= 0)
    if zeros:
        entry["zero_samples"] = zeros
    if not usable:
        entry["not_measured"] = (
            "a sample is not a finite number" if samples else "the benchmark recorded no samples"
        )
    if _is_number(item.get("ratio")):
        entry["ratio"] = round(float(item["ratio"]), 4)
    return entry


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

    metrics = {name: _swift_metric(item) for name, item in sorted(scenarios.items())}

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
            value = metric.get(key, "")
            if isinstance(value, bool) or not isinstance(value, (int, float, type(None))):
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
    window: int | None = DEFAULT_WINDOW,
) -> list[dict[str, Any]]:
    """Recorded snapshots for one runner and suite, oldest first.

    An unreadable snapshot is an error, not a gap: skipping it would silently
    compare against a different baseline than the one that was recorded. Pass
    `window=None` for the whole history, which `compare_snapshot` needs to skip
    past regressed runs without mistaking them for an empty history.
    """
    if perf_data_dir is None:
        return []
    if not perf_data_dir.is_dir():
        raise ValueError(f"performance history directory does not exist: {perf_data_dir}")

    records: list[dict[str, Any]] = []
    for path in sorted((perf_data_dir / "snapshots" / runner).glob("*.json")):
        snap = read_json(path)
        try:
            validate_snapshot(snap)
        except (ValueError, AttributeError, TypeError) as error:
            raise ValueError(f"unusable performance history {path}: {error}") from error
        if snap["runner"] != runner:
            raise ValueError(f"{path} was recorded on {snap['runner']!r}, not {runner!r}")
        if snap["suite"] == suite:
            records.append(snap)
    records.sort(key=lambda r: (r["timestamp"], r["commit"]))
    return records if window is None else records[-window:]


def _reference(metric: dict[str, Any], source: str, sets_level: bool = True) -> dict[str, Any]:
    return {
        "mean": _duration(metric.get("mean_ms")),
        "median": _duration(metric.get("median_ms")),
        "min": _duration(metric.get("min_ms")),
        "source": source,
        "sets_level": sets_level,
    }


def _pinned_runs(entry: dict[str, Any], runner: str) -> tuple[list[dict[str, Any]], str]:
    """Measured runs pinned for this runner, or the reason there are none."""
    baseline = entry.get("baseline")
    if baseline is None:
        if "mean_ms" in entry or "median_ms" in entry:
            return [], "the pinned number records no measurement behind it, so it was not used"
        return [], "nothing has been measured yet"
    if baseline.get("status") == "awaiting_measurement":
        return [], f"awaiting measurement: {baseline['reason']}"
    if baseline.get("status") != "measured":
        raise ValueError(f"unknown pinned baseline status {baseline.get('status')!r}")
    runs = baseline["runs"].get(runner)
    if not runs:
        return [], f"measured on {', '.join(sorted(baseline['runs']))}, not on {runner}"
    for run in runs:
        if not all(run.get(key) for key in ("run_id", "commit", "measured_at")):
            raise ValueError(f"pinned run lacks run_id, commit or measured_at: {run}")
    references = []
    for run in sorted(runs, key=lambda r: r["measured_at"]):
        reference = _reference(run, "pinned_baseline")
        if reference["mean"] is None and reference["median"] is None:
            raise ValueError(f"pinned run {run['run_id']} holds no duration")
        references.append(reference)
    return references, ""


def _within_corpus_tolerance(candidate_value: Any, other_value: Any) -> bool:
    if isinstance(candidate_value, bool) or isinstance(other_value, bool):
        return False
    if candidate_value == other_value:
        return True
    if not all(_duration(value) for value in (candidate_value, other_value)):
        return False
    return abs(candidate_value - other_value) <= CORPUS_SIZE_TOLERANCE * other_value


def _same_workload(candidate: dict[str, Any], other: dict[str, Any]) -> bool:
    candidate_corpus = candidate.get("corpus") or {}
    other_corpus = other.get("corpus") or {}
    if not _within_corpus_tolerance(
        candidate_corpus.get("total_bytes"), other_corpus.get("total_bytes")
    ):
        return False
    candidate_mermaid = (candidate_corpus.get("mermaid") or {}).get("total_blocks")
    other_mermaid = (other_corpus.get("mermaid") or {}).get("total_blocks")
    if candidate_mermaid is not None or other_mermaid is not None:
        return _within_corpus_tolerance(candidate_mermaid, other_mermaid)
    return True


def _baseline_runs(
    name: str,
    candidate: dict[str, Any],
    history: list[dict[str, Any]],
    pinned: list[dict[str, Any]],
    window: int,
) -> list[dict[str, Any]]:
    """The runs `name` is judged against, oldest first.

    A run recorded as a regression never counts. One recorded as "unconfirmed"
    still shows how much this runner varies, so it widens the spread, but it must
    not move the level, or a slowdown could become the baseline by repetition.
    An owner marks a deliberate slowdown "accepted", which restarts the window.
    """
    runs = list(pinned)
    for snap in history:
        metric = snap["metrics"].get(name)
        if metric is None or unmeasured_reason(metric) or not _same_workload(candidate, snap):
            continue
        status = snap.get("verdict", {}).get("metrics", {}).get(name)
        if status == "regression":
            continue
        if status == "accepted":
            runs = []
        runs.append(_reference(metric, "rolling_window", sets_level=status != "unconfirmed"))
    level_indexes = [i for i, run in enumerate(runs) if run["sets_level"]]
    return runs[level_indexes[-window:][0] :] if level_indexes else []


def _excess_pct(value: float, reference: float) -> float:
    return (value / reference - 1.0) * 100.0


def _fastest_is_slower(
    fastest: float | None, runs: list[dict[str, Any]], level: float, threshold_pct: float
) -> tuple[bool, float | None]:
    """Whether even the candidate's fastest sample is slower than the baseline.

    A busy machine delays some samples; slower code delays all of them. So with
    the baseline's fastest samples on record, the candidate's must have moved by
    at least half the threshold (midway between "unmoved" and "moved in full").
    Pinned runs may hold only a typical value; the fastest sample must exceed it.
    Without a fastest sample there is nothing to check and the spread decides.
    """
    if fastest is None:
        return True, None
    fastest_runs = [run["min"] for run in runs]
    if None in fastest_runs:
        return fastest > level, None
    moved = _excess_pct(fastest, statistics.median(fastest_runs))
    return moved >= threshold_pct / 2, moved


def _judge(
    metric: dict[str, Any],
    runs: list[dict[str, Any]],
    step_pct: float,
    drift_pct: float,
    alpha_z: float,
    gross_only: bool = False,
) -> dict[str, Any]:
    """Compare one measured metric with its baseline runs.

    The candidate is represented by its median, which one cold sample cannot
    move, and its own scatter never enters the noise estimate: a slow, erratic
    run must not excuse itself. Noise is how much whole baseline runs differ
    from each other, because that is what a single new run is exposed to.
    """
    level_runs = [run for run in runs if run["sets_level"]]
    # Compare like with like: the mean only when a baseline run recorded no median.
    statistic = "median" if all(run["median"] for run in runs) else "mean"
    if statistic == "mean" and not all(run["mean"] for run in runs):
        raise ValueError("baseline runs share neither a median nor a mean")
    value = float(metric[f"{statistic}_ms"])
    fastest = _duration(metric.get("min_ms"))
    level = statistics.median(run[statistic] for run in level_runs)
    if len(runs) >= MIN_RUNS_FOR_SPREAD:
        spread = statistics.stdev(run[statistic] for run in runs)
    else:
        spread = level * ASSUMED_RUN_SPREAD
    spread = max(spread, level * 0.01)

    delta = _excess_pct(value, level)
    z_step = (value - level) / (spread * math.sqrt(1 + 1 / len(level_runs)))
    slower, fastest_delta = _fastest_is_slower(fastest, level_runs, level, step_pct)
    step_regressed = delta >= step_pct and z_step >= alpha_z and slower

    anchor = level_runs[0][statistic]
    drift = _excess_pct(value, anchor)
    z_drift = (value - anchor) / (spread * math.sqrt(2))
    drift_regressed = (
        len(level_runs) >= MIN_RUNS_FOR_SPREAD
        and drift >= drift_pct
        and z_drift >= alpha_z
        and _fastest_is_slower(fastest, level_runs[:1], anchor, drift_pct)[0]
    )

    # In mean mode one cold sample could triple the mean, so ask the median too.
    typical_delta = min(delta, _excess_pct(metric["median_ms"], level))
    reason = None
    if typical_delta >= GROSS_REGRESSION_PCT:
        status = "regression"
    elif step_regressed or drift_regressed:
        status = "unconfirmed" if gross_only else "regression"
        if gross_only:
            slowdown = max(delta, drift)
            reason = f"{slowdown:+.0f}%, but this runner is too uneven to fail below three times slower"
    elif delta >= step_pct:
        status = "unconfirmed"
        reason = (
            f"{delta:+.0f}% is within the spread of the baseline runs"
            if z_step < alpha_z
            else "the fastest sample is not slower, which points at a busy machine"
        )
    else:
        status = "ok"
    return {
        "status": status,
        "reason": reason,
        "statistic": statistic,
        "candidate_ms": round(value, 6),
        "baseline_ms": round(level, 6),
        "window_start_ms": round(anchor, 6),
        "delta_window_pct": round(delta, 2),
        "fastest_delta_pct": None if fastest_delta is None else round(fastest_delta, 2),
        "cumulative_drift_pct": round(drift, 2),
        "z_score": round(max(z_step, z_drift), 2),
        "baseline_runs": len(level_runs),
        "baseline_source": "+".join(sorted({run["source"] for run in level_runs})),
    }


def compare_snapshot(
    candidate: dict[str, Any],
    history: list[dict[str, Any]],
    pinned_baseline: dict[str, Any] | None = None,
    step_regression_pct: float = DEFAULT_STEP_REGRESSION_PCT,
    cumulative_drift_pct: float = DEFAULT_CUMULATIVE_DRIFT_PCT,
    alpha_z: float = DEFAULT_ALPHA_Z,
    window: int = DEFAULT_WINDOW,
    gross_only: bool | None = None,
) -> dict[str, Any]:
    """Compare a candidate against pinned measured runs followed by recorded history."""
    validate_snapshot(candidate)
    suite, runner = candidate["suite"], candidate["runner"]
    effective_gross_only = runner in GROSS_ONLY_RUNNERS if gross_only is None else gross_only

    contract: dict[str, Any] = {}
    if pinned_baseline is not None and suite in SUITE_CONTRACT_KEYS:
        contract = pinned_baseline[SUITE_CONTRACT_KEYS[suite]]
    # The contract says what must be reported; a suite without one must keep
    # reporting whatever its latest recorded run did.
    expected = set(contract) or (set(history[-1]["metrics"]) if history else set())

    comparisons: list[dict[str, Any]] = []
    for name in sorted(expected | set(candidate["metrics"])):
        entry = contract.get(name, {})
        metric = candidate["metrics"].get(name)
        row: dict[str, Any] = {
            "metric": name,
            "statistic": None,
            "candidate_ms": None,
            "baseline_ms": None,
            "window_start_ms": None,
            "delta_window_pct": None,
            "fastest_delta_pct": None,
            "cumulative_drift_pct": None,
            "z_score": None,
            "baseline_runs": 0,
            "baseline_source": "none",
            "budget_ms": entry.get("budget_ms"),
            "over_budget": None,
        }
        comparisons.append(row)
        if metric is None:
            row.update(status="missing", reason="expected, but absent from this run")
            continue
        unmeasured = unmeasured_reason(metric)
        if unmeasured:
            row.update(status="not_measured", reason=unmeasured)
            continue
        if row["budget_ms"] is not None:
            row["over_budget"] = metric["median_ms"] > row["budget_ms"]

        pinned, unpinned_reason = _pinned_runs(entry, runner)
        runs = _baseline_runs(name, candidate, history, pinned, window)
        if runs:
            row.update(
                _judge(
                    metric, runs, step_regression_pct, cumulative_drift_pct, alpha_z,
                    gross_only=effective_gross_only,
                )
            )
        else:
            row.update(
                status="no_baseline",
                reason=unpinned_reason or "no comparable run has been recorded",
                statistic="median",
                candidate_ms=round(metric["median_ms"], 6),
            )
        if metric.get("zero_samples"):
            note = f"{metric['zero_samples']} of {metric['sample_count']} samples are 0 ms"
            row["reason"] = f"{row['reason']}; {note}" if row["reason"] else note

    statuses = [row["status"] for row in comparisons]
    sources = {s for row in comparisons for s in row["baseline_source"].split("+")} - {"none"}
    if "regression" in statuses:
        verdict = "regression"
    elif "not_measured" in statuses or "missing" in statuses:
        verdict = "not_measured"
    elif "no_baseline" in statuses:
        verdict = "no_baseline"
    elif "unconfirmed" in statuses:
        verdict = "unconfirmed"
    else:
        verdict = "pass"

    return {
        "schema_version": SCHEMA_VERSION,
        "suite": suite,
        "runner": runner,
        "commit": candidate["commit"],
        "verdict": verdict,
        "status_counts": {status: statuses.count(status) for status in ROW_BADGES},
        "baseline_source": "+".join(sorted(sources)) or "none",
        "window_size": max(row["baseline_runs"] for row in comparisons),
        "step_threshold_pct": step_regression_pct,
        "has_regression": verdict == "regression",
        "regressions": [row for row in comparisons if row["status"] == "regression"],
        "comparisons": comparisons,
        "conformance": candidate.get("conformance"),
    }


def settle_with_repeat(first: dict[str, Any], repeat: dict[str, Any]) -> dict[str, Any]:
    """Decide a regression by a second run compared with the same baseline.

    Only a metric that regressed in both runs is a regression. Which rule it
    broke does not matter: code that is 3.1 times slower can measure 2.9 times
    slower the second time, and that must count as the same finding. The runs
    are never averaged, nor the faster one picked, so no threshold moves.

    Everything that would fail a single run still fails from either one. That
    includes a gap in the first run, which its "regression" verdict outranks.
    """
    before, after = (
        {row["metric"]: row["status"] for row in report["comparisons"]} for report in (first, repeat)
    )
    names = sorted(set(before) | set(after))
    statuses = {name: (before.get(name, "missing"), after.get(name, "missing")) for name in names}
    flagged = [name for name in names if "regression" in statuses[name]]
    confirmed = [name for name in flagged if statuses[name] == ("regression", "regression")]
    unmeasured = [name for name in names if {"missing", "not_measured"} & set(statuses[name])]
    if confirmed:
        verdict = "regression"
    elif unmeasured:
        verdict = "not_measured"
    elif any("no_baseline" in pair for pair in statuses.values()):
        verdict = "no_baseline"
    else:
        verdict = "not_confirmed"
    return {
        "verdict": verdict,
        "confirmed": confirmed,
        "not_confirmed": [name for name in flagged if name not in confirmed],
        "unmeasured": unmeasured,
        "no_baseline": [name for name in names if "no_baseline" in statuses[name]],
        "error": None,
        "report": repeat,
    }


def compare_with_control(
    name: str,
    current: list[dict[str, Any]],
    previous: list[dict[str, Any]],
    threshold_pct: float,
) -> dict[str, Any]:
    """Whether `name` is slower than the previous commit, both on this machine.

    The runs alternated, so a slow spell reaches both commits, and the best run of
    each is the one it disturbed least. As against the recorded baseline, slower
    code must raise the typical sample by the threshold and the fastest by half.
    """

    def best(snapshots: list[dict[str, Any]], key: str) -> float:
        values = [_duration(snap["metrics"].get(name, {}).get(key)) for snap in snapshots]
        if None in values:
            raise ValueError(f"the control did not measure {key} of {name!r} in every run")
        return min(value for value in values if value is not None)

    medians = best(current, "median_ms"), best(previous, "median_ms")
    median_delta = _excess_pct(*medians)
    fastest_delta = _excess_pct(best(current, "min_ms"), best(previous, "min_ms"))
    slower = median_delta >= threshold_pct and fastest_delta >= threshold_pct / 2
    return {
        "metric": name,
        "slower": slower,
        "current_ms": medians[0],
        "previous_ms": medians[1],
        "delta_pct": round(median_delta, 2),
        "fastest_delta_pct": round(fastest_delta, 2),
    }


def _drift_only(name: str, reports: list[dict[str, Any]]) -> bool:
    """Whether `name` crept up over many commits rather than slowing down in one."""
    deltas = [row["delta_window_pct"] for row in _compared_runs(name, reports)]
    return all(
        delta is not None and delta < report["step_threshold_pct"]
        for delta, report in zip(deltas, reports)
    )


def settle_with_control(
    first: dict[str, Any],
    settled: dict[str, Any],
    current: list[dict[str, Any]],
    previous: list[dict[str, Any]],
    threshold_pct: float,
) -> dict[str, Any]:
    """Drop the confirmed regressions that the previous commit shows as well.

    Nothing else is excused. Cumulative drift stands, because one commit adds too
    little of it to show here, and so does a metric that was not measured or that
    has no baseline.
    """
    drifted = [
        name for name in settled["confirmed"] if _drift_only(name, [first, settled["report"]])
    ]
    rows = [
        compare_with_control(name, current, previous, threshold_pct)
        for name in settled["confirmed"]
        if name not in drifted
    ]
    confirmed = sorted(drifted + [row["metric"] for row in rows if row["slower"]])
    if confirmed:
        verdict = "regression"
    elif settled["unmeasured"]:
        verdict = "not_measured"
    elif settled["no_baseline"]:
        verdict = "no_baseline"
    else:
        verdict = "slow_machine"
    return {
        **settled,
        "verdict": verdict,
        "confirmed": confirmed,
        "control": {"previous_commit": previous[0]["commit"], "error": None, "drifted": drifted, "comparisons": rows},
    }


def measure_control(
    command: list[str], directory: Path, timeout: float, first: dict[str, Any]
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Run `command`, then return its runs of this commit and of the previous one."""
    groups = {
        side: [directory / f"{side}-{i}.json" for i in range(1, CONTROL_ROUNDS + 1)]
        for side in ("current", "previous")
    }
    for path in (path for paths in groups.values() for path in paths):
        path.unlink(missing_ok=True)
    subprocess.run(command, check=True, timeout=timeout)
    current, previous = ([read_json(path) for path in paths] for paths in groups.values())
    for snap in (*current, *previous):
        validate_snapshot(snap)
        for field in ("suite", "runner"):
            if snap[field] != first[field]:
                raise ValueError(f"the control measured {field} {snap[field]!r}, not {first[field]!r}")
    if {snap["commit"] for snap in current} != {first["commit"]}:
        raise ValueError("the control did not measure this commit")
    commits = {snap["commit"] for snap in previous}
    if len(commits) != 1 or first["commit"] in commits:
        raise ValueError("the control did not measure one earlier commit")
    return current, previous


def measure_repeat(
    command: list[str], output: Path, timeout: float, first: dict[str, Any]
) -> dict[str, Any]:
    """Run the benchmark `command` once and return the snapshot it wrote to `output`.

    Raises unless the command succeeded and measured what `first` did: a repeat
    that failed must never read as one that found nothing.
    """
    output.unlink(missing_ok=True)
    subprocess.run(command, check=True, timeout=timeout)
    repeat = read_json(output)
    validate_snapshot(repeat)
    for field in ("suite", "runner", "commit"):
        if repeat[field] != first[field]:
            raise ValueError(f"the repeat measured {field} {repeat[field]!r}, not {first[field]!r}")
    return repeat


def _format_ms(value: float | None) -> str:
    # Stages span 0.0003 ms to seconds, so fixed decimals would print "0.000 ms".
    return "—" if value is None else f"{value:.4g} ms" if value < 1 else f"{value:.3f} ms"


def _format_pct(value: float | None) -> str:
    return "—" if value is None else f"{value:+.2f}%"


def format_comparison_markdown(report: dict[str, Any]) -> str:
    counts = ", ".join(
        f"{count} {ROW_BADGES[status].lower()}"
        for status, count in report["status_counts"].items()
        if count
    )
    lines = [
        f"### Performance Trend Report ({report['suite']} / `{report['runner']}`)",
        "",
        f"- Commit: `{report['commit']}`",
        f"- Baseline: `{report['baseline_source']}` (up to {report['window_size']} runs)",
        f"- Status: **{VERDICTS[report['verdict']][1]}** ({counts})",
        "",
        "| Metric | Candidate | Baseline | vs Baseline | Fastest Sample | Cumulative Drift | Z-score "
        "| Target (not enforced) | Status |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
    ]
    notes: dict[str, list[str]] = {}  # metrics by reason, so a shared one prints once
    for row in report["comparisons"]:
        baseline = _format_ms(row["baseline_ms"])
        if row["baseline_runs"]:
            baseline += f" ({row['statistic']}, n={row['baseline_runs']})"
        z = "—" if row["z_score"] is None else f"{row['z_score']:.2f}"
        budget = "—" if row["budget_ms"] is None else f"{row['budget_ms']:g} ms"
        if row["over_budget"]:
            budget += " **exceeded**"
        lines.append(
            f"| `{row['metric']}` | {_format_ms(row['candidate_ms'])} | {baseline} "
            f"| {_format_pct(row['delta_window_pct'])} | {_format_pct(row['fastest_delta_pct'])} "
            f"| {_format_pct(row['cumulative_drift_pct'])} | {z} | {budget} "
            f"| {ROW_BADGES[row['status']]} |"
        )
        if row["reason"]:
            notes.setdefault(row["reason"], []).append(f"`{row['metric']}`")
    if notes:
        lines.append("")
        lines.extend(f"- {', '.join(metrics)}: {reason}" for reason, metrics in notes.items())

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


def _compared_runs(name: str, reports: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """The row for `name` in each report, blank where the report has none."""
    blank = {"status": "missing", "candidate_ms": None, "baseline_ms": None, "delta_window_pct": None}
    return [
        next((row for row in report["comparisons"] if row["metric"] == name), blank)
        for report in reports
    ]


def repeat_warning(first: dict[str, Any], settled: dict[str, Any]) -> str | None:
    """What to say about slowdowns that only one of the two runs showed."""
    details = []
    for name in settled["not_confirmed"]:
        rows = _compared_runs(name, [first, settled["report"]])
        deltas = [_format_pct(row["delta_window_pct"]) for row in rows]
        details.append(f"`{name}` (first run {deltas[0]}, repeat {deltas[1]})")
    if not details:
        return None
    return f"slower in only one of two benchmark runs, so not confirmed: {', '.join(details)}"


def control_warning(settled: dict[str, Any]) -> str | None:
    """What to say about slowdowns that the previous commit showed as well."""
    control = settled.get("control")
    if not control:
        return None
    if control["error"]:
        if settled["verdict"] == "unconfirmed":
            return (
                "could not compare with the previous commit; sub-3x slowdowns on this "
                f"uneven runner are left unconfirmed: {control['error']}"
            )
        return f"could not compare with the previous commit, so the regression stands: {control['error']}"
    details = [
        f"`{row['metric']}` ({_format_pct(row['delta_pct'])} against the previous commit)"
        for row in control["comparisons"]
        if not row["slower"]
    ]
    if not details:
        return None
    return f"slower than the baseline, but so is the previous commit on this machine: {', '.join(details)}"


def _format_control(control: dict[str, Any], *, verdict: str | None = None) -> list[str]:
    lines = ["", "#### Previous commit on this machine", ""]
    if control["error"]:
        if verdict == "unconfirmed":
            return [
                *lines,
                "Could not be compared; sub-3x slowdowns on this uneven runner are left "
                f"unconfirmed: {control['error']}",
            ]
        return [*lines, f"Could not be compared, so the regression stands: {control['error']}"]
    lines += [
        f"Best of {CONTROL_ROUNDS} alternating runs each, against `{control['previous_commit']}`.",
        "",
        "| Metric | Previous commit | This commit | Difference | Fastest Sample | Outcome |",
        "| --- | ---: | ---: | ---: | ---: | --- |",
    ]
    lines += [
        f"| `{row['metric']}` | {_format_ms(row['previous_ms'])} | {_format_ms(row['current_ms'])} "
        f"| {_format_pct(row['delta_pct'])} | {_format_pct(row['fastest_delta_pct'])} "
        f"| {'REGRESSION CONFIRMED' if row['slower'] else 'SLOW MACHINE'} |"
        for row in control["comparisons"]
    ]
    if control["drifted"]:
        names = ", ".join(f"`{name}`" for name in control["drifted"])
        lines += ["", f"Drift over many commits, which this cannot clear: {names}"]
    return lines


def format_repeated_markdown(first: dict[str, Any], settled: dict[str, Any]) -> str:
    """The outcome of a repeated benchmark, followed by both runs in full."""
    lines = [
        f"### Benchmark Repeated Once ({first['suite']} / `{first['runner']}`)",
        "",
        f"- Outcome: **{VERDICTS[settled['verdict']][1]}**",
    ]
    repeat = settled["report"]
    if settled["error"]:
        lines.append(f"- Why: {settled['error']}")
    if settled["unmeasured"]:
        lines.append(f"- Not measured in both runs: {', '.join(f'`{n}`' for n in settled['unmeasured'])}")
    control = settled.get("control")
    # What the two runs agreed on, which the control may have dropped since.
    unconfirmed_control = set((control or {}).get("unconfirmed", []))
    twice = sorted(set(settled["confirmed"]) | unconfirmed_control)
    if control and not control["error"]:
        twice = control["drifted"] + [row["metric"] for row in control["comparisons"]]
    flagged = sorted(twice + settled["not_confirmed"])
    if flagged:
        lines += [
            "",
            "| Metric | Baseline | First run | Repeat | Outcome |",
            "| --- | ---: | ---: | ---: | --- |",
        ]
        for name in flagged:
            rows = _compared_runs(name, [first, repeat])
            baseline = next(row["baseline_ms"] for row in rows if row["status"] == "regression")
            runs = [f"{_format_ms(r['candidate_ms'])} ({_format_pct(r['delta_window_pct'])})" for r in rows]
            outcome = "NOT CONFIRMED"
            if name in twice:
                if name in settled["confirmed"]:
                    outcome = "REGRESSION CONFIRMED"
                elif name in unconfirmed_control:
                    outcome = "SLOWER, UNCONFIRMED"
                else:
                    outcome = "SLOW MACHINE"
            lines.append(f"| `{name}` | {_format_ms(baseline)} | {runs[0]} | {runs[1]} | {outcome} |")
    if control:
        lines += _format_control(control, verdict=settled["verdict"])
    lines += ["", "#### First run", "", format_comparison_markdown(first)]
    if repeat:
        lines += ["#### Repeat", "", format_comparison_markdown(repeat)]
    return "\n".join(lines)


def render_dashboard_html(perf_data_dir: Path) -> str:
    index_path = perf_data_dir / "index.json"
    entries: list[dict[str, Any]] = read_json(index_path).get("entries", []) if index_path.is_file() else []

    rows_html = []
    for entry in reversed(entries[-50:]):
        metrics_str = ", ".join(
            f"{html.escape(k)}: {_format_ms(v['median_ms'])}"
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
            f"<td>{html.escape(str(entry.get('status', 'not judged')))}</td>"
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
        "    <thead><tr><th>Timestamp</th><th>Commit</th><th>Runner</th><th>Suite</th><th>Verdict</th><th>Medians</th><th>Corpus / Mermaid</th></tr></thead>\n"
        "    <tbody>\n"
        + "\n".join(rows_html)
        + "\n    </tbody>\n"
        "  </table>\n"
        "</body>\n"
        "</html>\n"
    )


def append_snapshot(
    perf_data_dir: Path,
    snapshot: dict[str, Any],
    pinned_baseline: dict[str, Any] | None = None,
) -> Path:
    """Record a snapshot together with how it compared when it was recorded.

    Every run is recorded, a regressed one included, so the trend stays visible
    and an empty branch can start. The stored verdict is what stops a regressed
    run from being used as a baseline later (see `_baseline_runs`).
    """
    validate_snapshot(snapshot)
    runner = snapshot["runner"]
    perf_data_dir.mkdir(parents=True, exist_ok=True)
    history = load_rolling_window(perf_data_dir, runner, snapshot["suite"], window=None)
    report = compare_snapshot(snapshot, history, pinned_baseline=pinned_baseline)
    snapshot = {
        **snapshot,
        "verdict": {
            "status": report["verdict"],
            "metrics": {row["metric"]: row["status"] for row in report["comparisons"]},
        },
    }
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
        "status": snapshot["verdict"]["status"],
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
    p_cmp.add_argument("--window", type=_positive_int, default=DEFAULT_WINDOW)
    p_cmp.add_argument("--step-threshold-pct", type=_positive_float, default=DEFAULT_STEP_REGRESSION_PCT)
    p_cmp.add_argument(
        "--cumulative-threshold-pct", type=_positive_float, default=DEFAULT_CUMULATIVE_DRIFT_PCT
    )
    p_cmp.add_argument("--markdown-out", type=Path, default=None)
    p_cmp.add_argument("--json-out", type=Path, default=None)
    p_cmp.add_argument(
        "--fail-on-regression",
        action="store_true",
        help="exit with the verdict's code (see the module docstring) instead of 0",
    )

    p_cmp.add_argument(
        "--repeat-command",
        type=shlex.split,
        default=None,
        help="on a regression, run this once to measure again; it must write --repeat-candidate",
    )
    p_cmp.add_argument("--repeat-candidate", type=Path, default=None)
    p_cmp.add_argument("--repeat-timeout", type=_positive_float, default=REPEAT_TIMEOUT_SECONDS)
    p_cmp.add_argument(
        "--control-command",
        type=shlex.split,
        default=None,
        help="on a confirmed regression, run this once to measure this commit and the previous "
        "one in alternation; it must write current-N.json and previous-N.json to --control-dir",
    )
    p_cmp.add_argument("--control-dir", type=Path, default=None)
    p_cmp.add_argument("--control-timeout", type=_positive_float, default=CONTROL_TIMEOUT_SECONDS)

    p_app = sub.add_parser("append", help="Append validated snapshot to perf-data directory")
    p_app.add_argument("--perf-data-dir", type=Path, required=True)
    p_app.add_argument("--snapshot", type=Path, required=True)
    p_app.add_argument("--baseline", type=Path, default=None)

    args = parser.parse_args(argv)
    try:
        return _run(args)
    except (OSError, ValueError, KeyError, TypeError) as error:
        # Never exit 1 here: that code means "compared, and found a regression".
        print(f"error: {args.command} could not run: {type(error).__name__}: {error}", file=sys.stderr)
        return EXIT_COULD_NOT_RUN


def _positive_int(text: str) -> int:
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError(f"must be at least 1, got {text}")
    return value


def _positive_float(text: str) -> float:
    value = float(text)
    if not math.isfinite(value) or value <= 0:
        raise argparse.ArgumentTypeError(f"must be a positive number, got {text}")
    return value


def _run_compare(args: argparse.Namespace) -> int:
    if (args.repeat_command is None) != (args.repeat_candidate is None) or args.repeat_command == []:
        raise ValueError("--repeat-command and --repeat-candidate need each other")
    if args.repeat_candidate and args.repeat_candidate.resolve() == args.candidate.resolve():
        raise ValueError("the repeat must not overwrite the run it is checking")
    if (args.control_command is None) != (args.control_dir is None) or args.control_command == []:
        raise ValueError("--control-command and --control-dir need each other")
    if args.control_command and not args.repeat_command:
        raise ValueError("--control-command needs --repeat-command")

    candidate = read_json(args.candidate)
    validate_snapshot(candidate)
    # Read once, so that a repeat is held to exactly the baseline of the first run.
    history = load_rolling_window(
        args.perf_data_dir, candidate["runner"], candidate["suite"], window=None
    )
    pinned = read_json(args.baseline) if args.baseline else None

    gross_only = candidate["runner"] in GROSS_ONLY_RUNNERS or (
        candidate["runner"] in CONTROL_VERIFIED_RUNNERS and args.control_command is None
    )

    def compare(snapshot: dict[str, Any], *, force_gross_only: bool | None = None) -> dict[str, Any]:
        return compare_snapshot(
            snapshot,
            history,
            pinned_baseline=pinned,
            window=args.window,
            step_regression_pct=args.step_threshold_pct,
            cumulative_drift_pct=args.cumulative_threshold_pct,
            gross_only=gross_only if force_gross_only is None else force_gross_only,
        )

    def write_report(report: dict[str, Any], markdown: str) -> None:
        print(markdown, flush=True)
        if args.markdown_out:
            args.markdown_out.parent.mkdir(parents=True, exist_ok=True)
            args.markdown_out.write_text(markdown, encoding="utf-8")
        if args.json_out:
            write_json(args.json_out, report)

    report = compare(candidate)
    verdict = report["verdict"]
    # Written before any repeat, so a job that is killed meanwhile still shows it.
    write_report(report, format_comparison_markdown(report))

    if verdict == "regression" and args.repeat_command:
        print("a metric regressed; measuring once more to confirm it", flush=True)
        try:
            repeat = measure_repeat(
                args.repeat_command, args.repeat_candidate, args.repeat_timeout, candidate
            )
            settled = settle_with_repeat(report, compare(repeat))
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
            settled = {
                "verdict": "not_repeated",
                "confirmed": [],
                "not_confirmed": [],
                "unmeasured": [],
                "error": f"{type(error).__name__}: {error}",
                "report": None,
            }
        verdict = settled["verdict"]
        write_report({**report, "repeat": settled}, format_repeated_markdown(report, settled))
        warnings = [repeat_warning(report, settled)]
        if verdict == "regression" and args.control_command:
            print("the repeat confirmed it; measuring the previous commit on this machine", flush=True)
            try:
                runs = measure_control(
                    args.control_command, args.control_dir, args.control_timeout, candidate
                )
                settled = settle_with_control(report, settled, *runs, args.step_threshold_pct)
            except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
                error_text = f"{type(error).__name__}: {error}"
                if candidate["runner"] in CONTROL_VERIFIED_RUNNERS:
                    # Without a working control run, an uneven runner only fails on
                    # gross (>= 3x) regressions confirmed in both runs; sub-3x
                    # slowdowns stay unconfirmed.
                    gross_settled = settle_with_repeat(
                        compare(candidate, force_gross_only=True),
                        compare(repeat, force_gross_only=True),
                    )
                    gross_confirmed = [
                        name for name in settled["confirmed"] if name in gross_settled["confirmed"]
                    ]
                    unconfirmed_control = [
                        name for name in settled["confirmed"] if name not in gross_confirmed
                    ]
                    if gross_confirmed:
                        next_verdict = "regression"
                    elif settled["unmeasured"]:
                        next_verdict = "not_measured"
                    elif settled["no_baseline"]:
                        next_verdict = "no_baseline"
                    else:
                        next_verdict = "unconfirmed"
                    settled = {
                        **settled,
                        "verdict": next_verdict,
                        "confirmed": gross_confirmed,
                        "control": {"error": error_text, "unconfirmed": unconfirmed_control},
                    }
                else:
                    # The regression was found and confirmed; only a clean control may drop it.
                    settled = {**settled, "control": {"error": error_text}}
            verdict = settled["verdict"]
            write_report({**report, "repeat": settled}, format_repeated_markdown(report, settled))
            warnings.append(control_warning(settled))
        for warning in filter(None, warnings):
            print(f"::warning::{warning}", flush=True)

    return VERDICTS[verdict][0] if args.fail_on_regression else EXIT_PASS


def _run(args: argparse.Namespace) -> int:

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
        return _run_compare(args)

    if args.command == "append":
        snap = read_json(args.snapshot)
        pinned = read_json(args.baseline) if args.baseline else None
        out = append_snapshot(args.perf_data_dir, snap, pinned_baseline=pinned)
        print(f"appended snapshot to {out}")
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
