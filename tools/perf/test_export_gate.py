"""Unit tests for tools/perf/export_gate.py."""

from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import sys
import tempfile
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import export_gate
import trend_store

BUDGETS = trend_store.read_json(export_gate.BASELINES)["benchmarks"]

# CPU median, CPU p95 and fastest wall-clock run, in ms, of the four stages that
# moved between two Intel jobs of one commit: 160902677570 failed, 160846430200
# (an hour earlier) passed.
SLOW_MACHINE = {
    "html_render_document_10k_math_heavy": (85.072, 97.499, 66.170),
    "html_render_fragment_10k_math_heavy": (87.391, 98.893, 66.466),
    "highlight_100_blocks_11_langs_utf8": (11.797, 49.766, 8.107),
    "highlight_100_blocks_11_langs_utf16": (12.122, 23.857, 8.237),
}
USUAL_MACHINE = {
    "html_render_document_10k_math_heavy": (49.583, 52.915, 48.161),
    "html_render_fragment_10k_math_heavy": (48.613, 52.982, 47.727),
    "highlight_100_blocks_11_langs_utf8": (9.638, 10.761, 6.844),
    "highlight_100_blocks_11_langs_utf16": (9.292, 11.082, 7.258),
}
UTF8 = "highlight_100_blocks_11_langs_utf8"
MATH = "html_render_document_10k_math_heavy"


def _record(stage: str, commit: str, numbers: tuple[float, float, float] | None = None) -> dict:
    """What `export_performance.rs` writes for `stage`; half of each budget by default."""
    budget = BUDGETS[stage]
    median_max, p95_max = budget["release_budget_ms"], budget["release_p95_budget_ms"]
    median, p95, fastest = numbers or (median_max / 2, p95_max / 2, median_max / 2)
    broken = {"cpu_median": median >= median_max, "wall_fastest": fastest >= median_max, "cpu_p95": p95 >= p95_max}
    spread = {"fastest": fastest, "median": median, "p95": p95, "worst": p95}
    return {
        "stage": stage,
        "commit": commit,
        "samples": 20,
        "wall": spread,
        "cpu": spread,
        "limits": {"median_ms": median_max, "p95_ms": p95_max},
        "breaches": [{"limit": limit, "why": f"{limit} broken"} for limit, over in broken.items() if over],
    }


def _write(directory: Path, commit: str, numbers: dict) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    for stage in BUDGETS:
        (directory / f"{stage}.json").write_text(json.dumps(_record(stage, commit, numbers.get(stage))))


# Copies the prepared rounds to where the gate looks for them.
FAKE_CONTROL = """\
import pathlib, shutil, sys
log, status, source, output = sys.argv[1:]
with open(log, "a") as stream:
    stream.write("control\\n")
shutil.copytree(source, output, dirs_exist_ok=True)
sys.exit(int(status))
"""


class GateCase(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.records = self.tmp / "records"
        self.prepared = self.tmp / "prepared"
        self.control_dir = self.tmp / "control"
        self.log = self.tmp / "control-runs"
        self.script = self.tmp / "fake_control.py"
        self.script.write_text(FAKE_CONTROL, encoding="utf-8")

    def rounds(self, current: list[dict], previous: list[dict], previous_commit: str = "before") -> None:
        for side, commit, runs in (("current", "head", current), ("previous", previous_commit, previous)):
            self.assertEqual(len(runs), 3)
            for i, numbers in enumerate(runs, 1):
                _write(self.prepared / f"{side}-{i}", commit, numbers)

    def gate(self, first: dict, status: int = 0, command: list | None = None, timeout: float = 30):
        if not self.records.exists():
            _write(self.records, "head", first)
        command = command or [
            sys.executable, self.script, self.log, status, self.prepared, self.control_dir,
        ]
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            code = export_gate.main(
                [
                    "--records", str(self.records), "--commit", "head",
                    "--control-dir", str(self.control_dir), "--control-timeout", str(timeout),
                    "--control-command", shlex.join(map(str, command)),
                ]
            )
        return code, stdout.getvalue()

    def control_runs(self) -> int:
        return len(self.log.read_text().splitlines()) if self.log.is_file() else 0

    def lines(self, output: str, level: str) -> list[str]:
        return [line for line in output.splitlines() if line.startswith(f"::{level}::")]


class VerdictTests(GateCase):
    def test_budgets_that_hold_pass_without_a_comparison(self) -> None:
        code, out = self.gate(USUAL_MACHINE)
        self.assertEqual((code, self.control_runs(), self.lines(out, "warning")), (0, 0, []))

    def test_a_slow_machine_with_an_equally_slow_previous_commit_passes_with_warnings(self) -> None:
        self.rounds([SLOW_MACHINE] * 3, [SLOW_MACHINE] * 3)
        code, out = self.gate(SLOW_MACHINE)
        self.assertEqual((code, self.control_runs(), self.lines(out, "error")), (0, 1, []))
        warnings = "\n".join(self.lines(out, "warning"))
        for stage in SLOW_MACHINE:
            self.assertIn(f"`{stage}`", warnings)
        self.assertIn("best of 3 here 49.766 ms, previous commit 49.766 ms", warnings)

    def test_the_same_numbers_against_a_previous_commit_at_normal_speed_fail(self) -> None:
        self.rounds([SLOW_MACHINE] * 3, [USUAL_MACHINE] * 3)
        code, out = self.gate(SLOW_MACHINE)
        errors = "\n".join(self.lines(out, "error"))
        self.assertEqual(code, 1)
        for stage in SLOW_MACHINE:
            self.assertIn(f"`{stage}`", errors)

    def test_a_slow_tail_in_this_commit_alone_fails(self) -> None:
        tail = {**USUAL_MACHINE, UTF8: (9.638, 49.766, 6.844)}
        self.rounds([tail] * 3, [USUAL_MACHINE] * 3)
        code, out = self.gate(tail)
        [error] = self.lines(out, "error")
        self.assertEqual(code, 1)
        self.assertIn(f"`{UTF8}` cpu_p95", error)

    def test_a_breach_that_does_not_come_back_passes_with_a_warning(self) -> None:
        self.rounds([SLOW_MACHINE, USUAL_MACHINE, USUAL_MACHINE], [USUAL_MACHINE] * 3)
        code, out = self.gate(SLOW_MACHINE)
        self.assertEqual((code, self.lines(out, "error")), (0, []))
        self.assertEqual(len(self.lines(out, "warning")), 4)
        self.assertIn("Not broken again", out)

    def test_two_of_three_runs_are_enough_to_recur(self) -> None:
        self.rounds([SLOW_MACHINE, SLOW_MACHINE, USUAL_MACHINE], [USUAL_MACHINE] * 3)
        self.assertEqual(self.gate(SLOW_MACHINE)[0], 1)

    def test_one_run_of_the_previous_commit_over_budget_is_not_enough(self) -> None:
        # Barely 1% apart: only the previous commit's own two runs under budget
        # stand between this commit and a pass.
        ours, under = {MATH: (86.0, 98.0, 60.0)}, {MATH: (84.9, 98.0, 60.0)}
        self.rounds([ours] * 3, [ours, under, under])
        code, out = self.gate(ours)
        self.assertEqual(code, 1)
        self.assertIn("the previous commit keeps this budget here", out)

    def test_the_best_run_of_each_commit_is_compared(self) -> None:
        ours, fast = {MATH: (110.0, 120.0, 60.0)}, {MATH: (87.0, 98.0, 60.0)}
        self.rounds([ours] * 3, [ours, ours, fast])
        code, out = self.gate(ours)
        self.assertEqual(code, 1)
        self.assertIn("best of 3 here 110.000 ms, previous commit 87.000 ms", out)

    def test_both_over_budget_but_this_commit_much_slower_fails(self) -> None:
        slower = {MATH: (110.0, 120.0, 90.0)}
        self.rounds([slower] * 3, [{MATH: (87.0, 98.0, 86.0)}] * 3)
        code, out = self.gate(slower)
        self.assertEqual(code, 1)
        self.assertIn("more slower than the previous one", out)

    def test_each_statistic_has_its_own_tolerance(self) -> None:
        # (median, p95, fastest) of a previous commit that is over one budget only.
        for index, limit, theirs in (
            (0, "cpu_median", (86.0, 98.0, 60.0)),
            (1, "cpu_p95", (60.0, 110.0, 50.0)),
            (2, "wall_fastest", (80.0, 98.0, 86.0)),
        ):
            tolerance = export_gate.TOLERANCE_PCT[limit]
            for over, expected in ((tolerance - 0.1, 0), (tolerance + 0.1, 1)):
                with self.subTest(limit=limit, over=over):
                    ours = list(theirs)
                    ours[index] *= 1 + over / 100
                    numbers = {MATH: tuple(ours)}
                    shutil.rmtree(self.records, ignore_errors=True)
                    self.rounds([numbers] * 3, [{MATH: theirs}] * 3)
                    self.assertEqual(self.gate(numbers)[0], expected)

    def test_another_limit_that_recurs_in_a_broken_stage_is_judged_too(self) -> None:
        first = {UTF8: (9.6, 30.0, 6.8)}
        rounds = {UTF8: (20.0, 30.0, 6.8)}
        self.rounds([rounds] * 3, [{UTF8: (9.6, 30.0, 6.8)}] * 3)
        code, out = self.gate(first)
        [error] = self.lines(out, "error")
        self.assertEqual(code, 1)
        self.assertIn("cpu_median", error)

    def test_a_stage_that_broke_only_in_the_comparison_is_named_and_passes(self) -> None:
        first = {UTF8: (9.6, 30.0, 6.8)}
        self.rounds([{MATH: (90.0, 98.0, 60.0)}] * 3, [USUAL_MACHINE] * 3)
        code, out = self.gate(first)
        self.assertEqual((code, self.lines(out, "error")), (0, []))
        warning = next(line for line in self.lines(out, "warning") if f"`{MATH}`" in line)
        self.assertIn("broken in 3 of 3 runs of this commit and 0 of the previous", warning)
        self.assertIn("The first run, which decides, kept every budget", warning)

    def test_too_few_samples_are_never_excused(self) -> None:
        _write(self.records, "head", {})
        record = _record(UTF8, "head")
        record["breaches"] = [{"limit": "samples", "why": "p95 needs 20 samples"}]
        (self.records / f"{UTF8}.json").write_text(json.dumps(record))
        code, out = self.gate({})
        self.assertEqual((code, self.control_runs()), (1, 0))
        self.assertIn("p95 needs 20 samples", out)


class CouldNotRunTests(GateCase):
    """Whatever stops the comparison leaves every broken budget standing."""

    def assert_stands(self, result: tuple[int, str], why: str) -> None:
        code, out = result
        self.assertEqual(code, 2, out)
        self.assertIn(why, out)

    def assert_breach_stands(self, result: tuple[int, str], why: str) -> None:
        self.assert_stands(result, why)
        self.assertIn(f"::error::`{MATH}`: cpu_median broken", result[1])

    def test_control_that_fails(self) -> None:
        self.rounds([SLOW_MACHINE] * 3, [SLOW_MACHINE] * 3)
        self.assert_breach_stands(self.gate(SLOW_MACHINE, status=101), "returned non-zero exit status 101")

    def test_control_that_cannot_start(self) -> None:
        result = self.gate(SLOW_MACHINE, command=[self.tmp / "no-such-command"])
        self.assert_breach_stands(result, "FileNotFoundError")

    def test_control_that_times_out_leaves_no_process_behind(self) -> None:
        pid_file = self.tmp / "grandchild"
        script = f"sleep 60 & echo $! > {shlex.quote(str(pid_file))}; wait"
        result = self.gate(SLOW_MACHINE, command=["sh", "-c", script], timeout=2)
        self.assert_breach_stands(result, "TimeoutExpired")
        grandchild = int(pid_file.read_text())
        for _ in range(100):
            try:
                os.kill(grandchild, 0)
            except ProcessLookupError:
                return
            time.sleep(0.05)
        self.fail(f"process {grandchild} outlived the timeout")

    def test_control_that_writes_nothing_cannot_reuse_old_records(self) -> None:
        for side, commit in (("current", "head"), ("previous", "before")):
            for i in (1, 2, 3):
                _write(self.control_dir / f"{side}-{i}", commit, SLOW_MACHINE)
        self.assert_breach_stands(self.gate(SLOW_MACHINE, command=["true"]), "no record of")

    def test_control_with_one_record_missing(self) -> None:
        self.rounds([SLOW_MACHINE] * 3, [SLOW_MACHINE] * 3)
        (self.prepared / "previous-3" / f"{MATH}.json").unlink()
        self.assert_breach_stands(self.gate(SLOW_MACHINE), f"no record of {MATH}")

    def test_control_that_measured_no_earlier_commit(self) -> None:
        self.rounds([SLOW_MACHINE] * 3, [SLOW_MACHINE] * 3, previous_commit="head")
        self.assert_breach_stands(self.gate(SLOW_MACHINE), "one earlier commit")

    def test_control_that_measured_two_earlier_commits(self) -> None:
        self.rounds([SLOW_MACHINE] * 3, [SLOW_MACHINE] * 3)
        _write(self.prepared / "previous-2", "other", SLOW_MACHINE)
        self.assert_breach_stands(self.gate(SLOW_MACHINE), "one earlier commit")

    def test_control_that_measured_the_wrong_commit_as_current(self) -> None:
        self.rounds([SLOW_MACHINE] * 3, [SLOW_MACHINE] * 3)
        _write(self.prepared / "current-2", "other", SLOW_MACHINE)
        self.assert_breach_stands(self.gate(SLOW_MACHINE), "expected head")

    def test_first_run_with_a_missing_stage(self) -> None:
        _write(self.records, "head", {})
        (self.records / f"{MATH}.json").unlink()
        self.assert_stands(self.gate({}), f"no record of {MATH}")
        self.assertEqual(self.control_runs(), 0)

    def test_first_run_with_a_stage_recorded_twice(self) -> None:
        _write(self.records, "head", {})
        shutil.copy(self.records / f"{MATH}.json", self.records / "zz-copy.json")
        self.assert_stands(self.gate({}), "recorded twice")

    def test_first_run_that_recorded_nothing(self) -> None:
        self.records.mkdir()
        self.assert_stands(self.gate({}), "no record of")

    def test_first_run_of_another_commit(self) -> None:
        _write(self.records, "stale", {})
        self.assert_stands(self.gate({}), "expected head")

    def test_first_run_with_an_unusable_record(self) -> None:
        for name, text in (
            ("truncated", '{"stage": '),
            ("duplicate key", '{"stage": "a", "stage": "b"}'),
            ("no timing", json.dumps({**_record(MATH, "head"), "cpu": {}})),
            ("zero", json.dumps(_record(MATH, "head", (0.0, 1.0, 1.0)))),
            ("unknown limit", json.dumps({**_record(MATH, "head"), "breaches": [{"limit": "rss", "why": ""}]})),
            ("unknown stage", json.dumps({**_record(MATH, "head"), "stage": "new_stage"})),
        ):
            with self.subTest(name):
                _write(self.records, "head", {})
                (self.records / f"{MATH}.json").write_text(text)
                self.assert_stands(self.gate({}), "could not be judged")


if __name__ == "__main__":
    unittest.main()
