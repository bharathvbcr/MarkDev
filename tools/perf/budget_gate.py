#!/usr/bin/env python3
"""Judge the timing budgets that `just test-core-perf` recorded.

A Release run of `core/tests/export_performance.rs` records each export stage
instead of failing on a broken budget, and `core/tests/performance.rs` does the
same for its full parse. With no broken budget there is nothing more to do.
Otherwise the control command times this commit and the previous one on this
machine, in alternation, and each stage that broke a budget is judged limit by
limit:

- broken again in fewer than 2 of the 3 runs of this commit: it passes, with a
  warning;
- broken in at least 2 of 3 runs of the previous commit too, and this commit's
  best run is not slower than the previous one's: it passes, with a warning;
- anything else fails.

A limit that breaks only in the comparison runs of a stage that kept its budgets
is reported as a warning: the first run is the gate, and it passed there.

    0  every budget held, or each broken one was excused with a warning
    1  a stage broke its budget and the comparison did not excuse it
    2  the records or the comparison could not be used, so nothing is excused
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
from typing import Any

import trend_store

# Where each limit's statistic is in a record, and which of its limits it is.
LIMITS = {
    "cpu_median": ("cpu", "median", "median_ms"),
    "wall_fastest": ("wall", "fastest", "median_ms"),
    "cpu_p95": ("cpu", "p95", "p95_ms"),
    "wall_median": ("wall", "median", "frame_ms"),
}
# The full parse of `performance.rs`, which the baselines do not list: it is held
# to one frame on the wall clock, and every stage they do list to the other three.
PARSE_STAGE = "full_parse_10k_lines"
PARSE_LIMITS = ("wall_median",)
EXPORT_LIMITS = ("cpu_median", "wall_fastest", "cpu_p95")
# Too few samples is a fault in the harness, which the previous commit is timed
# by as well, so no comparison can excuse it.
NEVER_EXCUSED = "samples"
# This commit fails if it is this many percent slower than the previous one in
# the statistic that broke. Fifteen comparisons of identical code through
# `just core-perf-control` (2026-12-27, Apple silicon at load 15 to 55, 285
# stage results each) exceeded Criterion's 10% step in 5% of medians, 4% of
# fastest runs and 9% of p95s, which would fail unchanged code far too often.
# These leave 0.7%, 0.7% and 1.8%; the largest were +22%, +16% and +56%. Intel
# CI runners may spread differently.
#
# The parse's wall median is of 7 samples. In 41 such comparisons of identical
# code (the same day and Mac, load 18 to 48) it was 9% apart at the 95th
# percentile and 21% at most; 15% would have failed 2 of them and 20% one.
TOLERANCE_PCT = {
    "cpu_median": 15.0,
    "wall_fastest": 15.0,
    "cpu_p95": 25.0,
    "wall_median": 25.0,
}
# A from-scratch Release build of the previous commit and six rounds of tests.
CONTROL_TIMEOUT_SECONDS = 900.0
BASELINES = Path(__file__).resolve().parents[2] / "core/tests/perf_baselines.json"

Records = dict[str, dict[str, Any]]


def _broken(record: dict[str, Any]) -> set[str]:
    return {breach["limit"] for breach in record["breaches"]}


def _limits(stage: str) -> tuple[str, ...]:
    """The limits `stage` is held to. Its record has no say in this."""
    return PARSE_LIMITS if stage == PARSE_STAGE else EXPORT_LIMITS


def _value(record: dict[str, Any], limit: str) -> float:
    clock, statistic, _ = LIMITS[limit]
    return record[clock][statistic]


def read_records(directory: Path, stages: set[str], commit: str | None = None) -> Records:
    """One record for every expected stage, all of one commit.

    Raises on anything else: a stage that was not measured must not pass as one
    that kept its budget.
    """
    records: Records = {}
    for path in sorted(directory.glob("*.json")):
        record = trend_store.read_json(path)
        stage = record["stage"]
        if stage not in stages:
            raise ValueError(f"{path}: {stage!r} is not an expected stage")
        if stage in records:
            raise ValueError(f"{path}: {stage!r} is recorded twice")
        if not isinstance(record["commit"], str) or not record["commit"]:
            raise ValueError(f"{path}: no commit")
        # Only the export stages need a sample count of their own.
        allowed = set(_limits(stage)) | ({NEVER_EXCUSED} if stage != PARSE_STAGE else set())
        unknown = _broken(record) - allowed
        if unknown:
            raise ValueError(f"{path}: {stage!r} has no limits {sorted(unknown)}")
        for limit in _limits(stage):
            values = _value(record, limit), record["limits"][LIMITS[limit][2]]
            if None in [trend_store._duration(value) for value in values]:
                raise ValueError(f"{path}: {limit} is not a duration: {values}")
        records[stage] = record
    missing = sorted(stages - set(records))
    if missing:
        raise ValueError(f"{directory}: no record of {', '.join(missing)}")
    commits = {record["commit"] for record in records.values()}
    if len(commits) != 1 or (commit is not None and commits != {commit}):
        raise ValueError(f"{directory}: recorded commit {sorted(commits)}, expected {commit}")
    return records


def judge(first: Records, current: list[Records], previous: list[Records]) -> tuple[list[str], list[str]]:
    """What fails, and what only warns, after the alternating runs."""
    failures: list[str] = []
    warnings: list[str] = []
    rounds = len(current)
    # Two of three, so that one disturbed run decides nothing either way.
    most = rounds // 2 + 1
    for stage in sorted(first):
        first_broke = _broken(first[stage])
        for limit in _limits(stage):
            again, before = (
                sum(limit in _broken(run[stage]) for run in runs) for runs in (current, previous)
            )
            if limit not in first_broke and not again:
                continue
            ours, theirs = (min(_value(run[stage], limit) for run in runs) for runs in (current, previous))
            budget = first[stage]["limits"][LIMITS[limit][2]]
            delta = trend_store._excess_pct(ours, theirs)
            numbers = (
                f"`{stage}` {limit}: first run {trend_store._format_ms(_value(first[stage], limit))}, "
                f"best of {rounds} here {trend_store._format_ms(ours)}, previous commit "
                f"{trend_store._format_ms(theirs)} ({trend_store._format_pct(delta)}), "
                f"budget {budget:g} ms; broken in {again} of {rounds} runs of this commit "
                f"and {before} of the previous"
            )
            if not first_broke:
                warnings.append(f"{numbers}. The first run, which decides, kept every budget of this stage")
            elif again < most:
                if limit in first_broke:
                    warnings.append(f"{numbers}. Not broken again, so not confirmed")
                else:
                    warnings.append(f"{numbers}. Not broken in the first run")
            elif before >= most and delta < TOLERANCE_PCT[limit]:
                warnings.append(f"{numbers}. The previous commit is over budget here too")
            else:
                why = (
                    "the previous commit keeps this budget here"
                    if before < most
                    else f"this commit is {TOLERANCE_PCT[limit]:g}% or more slower than the previous one"
                )
                failures.append(f"{numbers}. Fails: {why}")
    return failures, warnings


def run_bounded(command: list[str], timeout: float) -> None:
    """Run `command`, and on a timeout kill it with every process it started."""
    process = subprocess.Popen(command, start_new_session=True)
    try:
        status = process.wait(timeout=timeout)
    except BaseException:
        # Its own group, so this reaches nothing that this script did not start.
        os.killpg(process.pid, signal.SIGKILL)
        process.wait()
        raise
    if status:
        raise subprocess.CalledProcessError(status, command)


def measure(
    command: list[str], directory: Path, timeout: float, stages: set[str], commit: str
) -> tuple[list[Records], list[Records]]:
    """Run `command`, then read its records of this commit and of the previous one."""
    groups = {
        side: [directory / f"{side}-{i}" for i in range(1, trend_store.CONTROL_ROUNDS + 1)]
        for side in ("current", "previous")
    }
    for round_dir in (d for dirs in groups.values() for d in dirs):
        for path in round_dir.glob("*.json"):
            path.unlink()
    run_bounded(command, timeout)
    current = [read_records(d, stages, commit) for d in groups["current"]]
    previous = [read_records(d, stages) for d in groups["previous"]]
    commits = {record["commit"] for run in previous for record in run.values()}
    if len(commits) != 1 or commit in commits:
        raise ValueError(f"the control did not measure one earlier commit: {sorted(commits)}")
    return current, previous


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Judge the recorded timing budgets")
    parser.add_argument("--records", type=Path, required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument(
        "--control-command",
        type=shlex.split,
        required=True,
        help="run once if a budget broke; it must write current-N and previous-N to --control-dir",
    )
    parser.add_argument("--control-dir", type=Path, required=True)
    parser.add_argument(
        "--control-timeout", type=trend_store._positive_float, default=CONTROL_TIMEOUT_SECONDS
    )
    parser.add_argument("--baselines", type=Path, default=BASELINES)
    args = parser.parse_args(argv)

    errors = (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError)
    try:
        stages = {*trend_store.read_json(args.baselines)["benchmarks"], PARSE_STAGE}
        first = read_records(args.records, stages, args.commit)
    except errors as error:
        print(f"::error::timing budgets could not be judged: {type(error).__name__}: {error}")
        return trend_store.EXIT_COULD_NOT_RUN

    breaches = [
        f"`{stage}`: {breach['why']}" for stage, record in sorted(first.items()) for breach in record["breaches"]
    ]
    if not breaches:
        print(f"timing budgets: all {len(first)} stages kept them")
        return trend_store.EXIT_PASS
    if any(NEVER_EXCUSED in _broken(record) for record in first.values()):
        for breach in breaches:
            print(f"::error::{breach}")
        return trend_store.EXIT_REGRESSION

    print("\n".join([f"timing budgets broken: {len(breaches)}", *breaches]))
    print("timing the previous commit on this machine", flush=True)
    try:
        runs = measure(args.control_command, args.control_dir, args.control_timeout, stages, args.commit)
    except errors as error:
        for breach in breaches:
            print(f"::error::{breach}")
        print(
            "::error::could not compare with the previous commit, so every broken budget stands: "
            f"{type(error).__name__}: {error}"
        )
        return trend_store.EXIT_COULD_NOT_RUN

    failures, warnings = judge(first, *runs)
    for warning in warnings:
        print(f"::warning::{warning}")
    for failure in failures:
        print(f"::error::{failure}")
    return trend_store.EXIT_REGRESSION if failures else trend_store.EXIT_PASS


if __name__ == "__main__":
    raise SystemExit(main())
