#!/usr/bin/env python3
"""Compare Criterion benchmark outputs against committed baselines.

Reads `core/benches/baselines/*.json` and the matching Criterion JSON files in
`core/target/criterion/<group>/<bench_id>/new/{estimates,sample}.json`, prints
a p50/p95 comparison table, verifies every expected benchmark ran, and enforces
frame-budget and catastrophic-regression guards.
"""

from __future__ import annotations

import json
import math
import os
import sys
from pathlib import Path

SUITE_GROUPS = {
    "parse": "full_parse",
    "incremental": "incremental",
}

# Hard p50 budgets (ms) enforced regardless of runner hardware.
HARD_P50_BUDGETS_MS = {
    ("incremental", "prose_shift_10k_lines"): 1.0,
    ("incremental", "table_row_inline_10k_rows"): 16.6,
    ("incremental", "table_row_link_10k_rows"): 16.6,
    ("incremental", "changelog_paragraph_inline"): 16.6,
}

# Relative p50 regression thresholds against committed baselines.
WARN_RATIO = 1.25
FAIL_RATIO = float(os.environ.get("MARKDEV_BENCH_FAIL_RATIO", "4.0"))


def compute_p95_ms(sample_path: Path, fallback_ms: float) -> float:
    if not sample_path.exists():
        return fallback_ms
    data = json.loads(sample_path.read_text(encoding="utf-8"))
    iters = data.get("iters", [])
    times = data.get("times", [])
    per_iter = sorted(
        (t / n) / 1_000_000.0
        for n, t in zip(iters, times)
        if n and n > 0
    )
    if not per_iter:
        return fallback_ms
    idx = min(max(math.ceil(len(per_iter) * 0.95) - 1, 0), len(per_iter) - 1)
    return per_iter[idx]


def main() -> int:
    repo_root = Path(__file__).resolve().parents[2]
    core_dir = repo_root / "core"
    baselines_dir = core_dir / "benches" / "baselines"
    criterion_dir = Path(
        os.environ.get("CARGO_TARGET_DIR", str(core_dir / "target"))
    ) / "criterion"

    baseline_files = sorted(baselines_dir.glob("*.json"))
    if not baseline_files:
        print(f"error: no baseline JSON files found under {baselines_dir}", file=sys.stderr)
        return 1

    failures: list[str] = []
    warnings: list[str] = []

    for baseline_path in baseline_files:
        payload = json.loads(baseline_path.read_text(encoding="utf-8"))
        suite = payload["suite"]
        group = SUITE_GROUPS.get(suite, suite)
        benchmarks = payload["benchmarks"]

        print(f"\n=== Criterion baseline check: {suite} ({baseline_path.relative_to(repo_root)}) ===")
        print(
            f"  {'benchmark':<36} {'p50 (ms)':>10} {'base p50':>10} {'delta':>9}"
            f" | {'p95 (ms)':>10} {'base p95':>10} {'delta':>9}"
        )

        for bench_id, base in benchmarks.items():
            new_dir = criterion_dir / group / bench_id / "new"
            estimates_path = new_dir / "estimates.json"
            if not estimates_path.exists():
                failures.append(f"missing Criterion output: {estimates_path}")
                continue

            estimates = json.loads(estimates_path.read_text(encoding="utf-8"))
            p50_ms = estimates["median"]["point_estimate"] / 1_000_000.0
            p95_ms = compute_p95_ms(new_dir / "sample.json", p50_ms)

            base_p50 = float(base["p50_ms"])
            base_p95 = float(base["p95_ms"])
            d50 = ((p50_ms - base_p50) / max(base_p50, 1e-6)) * 100.0
            d95 = ((p95_ms - base_p95) / max(base_p95, 1e-6)) * 100.0

            print(
                f"  {bench_id:<36} {p50_ms:>10.4f} {base_p50:>10.4f} {d50:>+8.1f}%"
                f" | {p95_ms:>10.4f} {base_p95:>10.4f} {d95:>+8.1f}%"
            )

            budget = HARD_P50_BUDGETS_MS.get((suite, bench_id))
            if budget is not None and p50_ms > budget:
                failures.append(
                    f"{suite}/{bench_id}: p50 {p50_ms:.3f}ms exceeds hard budget {budget:.1f}ms"
                )

            ratio = p50_ms / max(base_p50, 1e-6)
            if ratio > FAIL_RATIO:
                failures.append(
                    f"{suite}/{bench_id}: p50 {p50_ms:.3f}ms is {ratio:.2f}x baseline "
                    f"{base_p50:.3f}ms (threshold {FAIL_RATIO:.2f}x)"
                )
            elif ratio > WARN_RATIO:
                warnings.append(
                    f"{suite}/{bench_id}: p50 {p50_ms:.3f}ms is {ratio:.2f}x baseline "
                    f"{base_p50:.3f}ms (+{d50:.1f}%)"
                )

    for warning in warnings:
        print(f"warning: {warning}")

    if failures:
        for failure in failures:
            print(f"error: {failure}", file=sys.stderr)
        return 1

    print("\n[bench] All Criterion baselines verified.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
