"""Unit tests for tools/perf/trend_store.py."""

from __future__ import annotations

import contextlib
import io
import json
import re
import math
from pathlib import Path
import shlex
import statistics
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import trend_store


def _make_rust_snapshot(
    commit: str,
    timestamp: str,
    stage3_mean_ms: float,
    stage3_std_ms: float = 0.08,
    runner: str = "macos-26",
) -> dict:
    return {
        "schema_version": 1,
        "suite": "rust_core",
        "runner": runner,
        "commit": commit,
        "timestamp": timestamp,
        "metrics": {
            "stage1_parse": {
                "mean_ms": 2.55,
                "median_ms": 2.54,
                "std_dev_ms": 0.05,
                "p95_ms": 2.65,
                "min_ms": 2.48,
                "max_ms": 2.70,
                "sample_count": 30,
            },
            "stage3_html": {
                "mean_ms": stage3_mean_ms,
                "median_ms": stage3_mean_ms,
                "std_dev_ms": stage3_std_ms,
                "p95_ms": stage3_mean_ms + 0.15,
                "min_ms": stage3_mean_ms - 0.10,
                "max_ms": stage3_mean_ms + 0.20,
                "sample_count": 30,
            },
        },
        "conformance": {
            "commonmark_gfm_obsidian": {"total": 18, "pass": 14, "xfail": 4, "by_suite": {}},
            "mermaid": {
                "total_diagrams": 10,
                "native_supported": 6,
                "html_supported": 6,
                "divergences": 2,
                "security_cases": 2,
            },
        },
    }


def _measured(runner: str, *means: float, **extra) -> dict:
    """A pinned contract entry backed by one recorded run per mean."""
    return {
        "budget_ms": 1000.0,
        "baseline": {
            "status": "measured",
            "runs": {
                runner: [
                    {
                        "run_id": 1000 + i,
                        "commit": f"{i:040x}",
                        "measured_at": f"2026-12-{i + 1:02d}T00:00:00Z",
                        "mean_ms": mean,
                        **extra,
                    }
                    for i, mean in enumerate(means)
                ]
            },
        },
    }


# samples_ms of keystroke_table_heavy_10k_lines and source_mode_keystroke_tables
# in a real Release MarkDevBench run (2026-12-21, a heavily loaded M5 Pro).
REAL_TABLE_KEYSTROKE = [4999.295, 390.142, 504.543, 480.849, 663.140, 420.664, 512.406, 438.225]
REAL_CLAMPED_TO_ZERO = [0.0] * 7
# parse_10k_lines from that run and from a second one of the same binary, taken
# while the machine was busier: the median doubled, the fastest sample did not.
REAL_PARSE = [4.4781, 3.256, 3.206, 3.1871, 3.152, 3.1919, 3.177, 3.526, 3.4699]
REAL_PARSE_BUSY = [18.464, 4.846, 3.495, 37.169, 6.758, 4.4831, 3.217, 13.024, 17.49]


class CompareCli:
    """Drives collect-swift, append and compare the way CI does."""

    def __init__(self, tmp: Path) -> None:
        self.tmp = tmp
        self.history = tmp / "perf-data"
        self.count = 0

    def run(self, *args: object) -> int:
        try:
            return trend_store.main([str(a) for a in args])
        except Exception as error:  # an uncaught crash is Python's exit code 1
            self.crash = error
            return 1

    def collect(self, scenarios: dict[str, list[float]], raw: str | None = None) -> Path:
        self.count += 1
        source = self.tmp / f"bench-{self.count}.json"
        snapshot = self.tmp / f"snapshot-{self.count}.json"
        payload = {
            "configuration": "Release",
            "scenarios": {
                name: {
                    "samples_ms": samples,
                    "mean_ms": statistics.fmean(samples) if samples else 0,
                    "median_ms": statistics.median(samples) if samples else 0,
                    "min_ms": min(samples, default=0),
                    "p95_ms": max(samples, default=0),
                    "max_ms": max(samples, default=0),
                }
                for name, samples in scenarios.items()
            },
        }
        source.write_text(raw or json.dumps(payload), encoding="utf-8")
        code = self.run(
            "collect-swift", "--input", source, "--runner", "xcode-27",
            "--commit", f"commit{self.count:06d}", "--output", snapshot,
        )
        if code != 0:
            return Path("collect-failed")
        # One run per second at most is distinguishable, so space them out.
        data = json.loads(snapshot.read_text(encoding="utf-8"))
        data["timestamp"] = f"2026-12-{self.count:02d}T00:00:00Z"
        snapshot.write_text(json.dumps(data), encoding="utf-8")
        return snapshot

    def append(self, snapshot: Path) -> int:
        return self.run("append", "--perf-data-dir", self.history, "--snapshot", snapshot)

    def compare(self, snapshot: Path, contract: dict | None = None, suite_key: str = "swift_release_scenarios"):
        """Exit code, report and Markdown of a gating comparison."""
        report_path, markdown_path = self.tmp / "report.json", self.tmp / "report.md"
        report_path.unlink(missing_ok=True)
        markdown_path.unlink(missing_ok=True)
        args: list[object] = [
            "compare", "--candidate", snapshot, "--fail-on-regression",
            "--json-out", report_path, "--markdown-out", markdown_path,
        ]
        if self.history.exists():
            args += ["--perf-data-dir", self.history]
        if contract is not None:
            baseline = self.tmp / "baseline.json"
            baseline.write_text(json.dumps({suite_key: contract}), encoding="utf-8")
            args += ["--baseline", baseline]
        code = self.run(*args)
        report = json.loads(report_path.read_text()) if report_path.is_file() else None
        markdown = markdown_path.read_text() if markdown_path.is_file() else ""
        return code, report, markdown


def _status(report: dict | None, metric: str) -> str:
    rows = report["comparisons"] if report else []
    return next((row["status"] for row in rows if row["metric"] == metric), "not in the report")


class GateTests(unittest.TestCase):
    """What the CI gate decides, on real sample shapes and hostile input."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cli = CompareCli(Path(tmp.name))

    def record(self, **scenarios: list[float]) -> None:
        self.assertEqual(self.cli.append(self.cli.collect(scenarios)), 0)

    def assert_not_ok(self, markdown: str, metric: str) -> None:
        row = next(line for line in markdown.splitlines() if line.startswith(f"| `{metric}`"))
        self.assertNotRegex(row, r"\| OK \|$")

    # --- slowdowns -------------------------------------------------------

    def test_huge_slowdown_with_one_cold_outlier_fails(self) -> None:
        for _ in range(3):
            self.record(table_keystroke=[6.9, 6.5, 6.6, 6.4, 6.7, 6.5, 6.6, 6.5])
        code, report, _ = self.cli.compare(self.cli.collect({"table_keystroke": REAL_TABLE_KEYSTROKE}))
        self.assertEqual((code, _status(report, "table_keystroke")), (1, "regression"))

    def test_tripled_time_fails_even_when_one_sample_was_fast(self) -> None:
        self.record(s=[5.0, 5.1, 5.2, 5.0, 5.1])
        code, _, _ = self.cli.compare(self.cli.collect({"s": [5.0, 90.0, 16.0, 40.0, 15.5]}))
        self.assertEqual(code, 1)

    def test_steady_modest_slowdown_fails(self) -> None:
        for _ in range(3):
            self.record(s=[10.0, 10.2, 10.1, 9.9, 10.0])
        code, _, _ = self.cli.compare(self.cli.collect({"s": [11.6, 11.8, 11.7, 11.5, 11.6]}))
        self.assertEqual(code, 1)

    def test_one_cold_sample_alone_passes(self) -> None:
        for _ in range(3):
            self.record(s=[10.0, 10.2, 10.1, 9.9, 10.0])
        code, report, _ = self.cli.compare(self.cli.collect({"s": [400.0, 10.1, 10.0, 10.2, 9.9]}))
        self.assertEqual((code, _status(report, "s")), (0, "ok"))

    def test_busy_machine_is_reported_but_does_not_fail(self) -> None:
        for _ in range(3):
            self.record(parse=REAL_PARSE)
        code, report, markdown = self.cli.compare(self.cli.collect({"parse": REAL_PARSE_BUSY}))
        self.assertEqual((code, _status(report, "parse")), (0, "unconfirmed"))
        self.assert_not_ok(markdown, "parse")

    def test_repeated_real_ci_runs_of_unchanged_code_pass(self) -> None:
        # stage4_highlight on macos-26-intel: runs 50380621222, 50382041191,
        # 50587307528 and 50588058231 benchmarked an identical highlighter.
        # Not covered: two of the thirteen macos-26 runs fail this same exercise,
        # because the whole job was slow (see docs/performance.md).
        means = [0.326, 0.326, 0.324, 0.347]
        for i, mean in enumerate(means):
            candidate = _make_rust_snapshot("c", "2026-12-21T00:00:00Z", mean, 0.004, "macos-26-intel")
            del candidate["metrics"]["stage1_parse"]
            path = self.cli.tmp / "rust.json"
            path.write_text(json.dumps(candidate), encoding="utf-8")
            others = means[:i] + means[i + 1 :]
            contract = {"stage3_html": _measured("macos-26-intel", *others)}
            with self.subTest(candidate=mean):
                code, report, _ = self.cli.compare(path, contract, "rust_stages")
                self.assertEqual((code, _status(report, "stage3_html")), (0, "ok"))

    # --- nothing measured ------------------------------------------------

    def test_scenario_clamped_to_zero_is_not_a_pass(self) -> None:
        self.record(source_mode=[4.6, 4.7, 4.5], other=[1.0, 1.1, 1.0])
        candidate = self.cli.collect({"source_mode": REAL_CLAMPED_TO_ZERO, "other": [1.0, 1.1, 1.0]})
        code, report, markdown = self.cli.compare(candidate)
        self.assertEqual((code, _status(report, "source_mode")), (3, "not_measured"))
        self.assertEqual(_status(report, "other"), "ok")
        self.assert_not_ok(markdown, "source_mode")
        self.assertNotIn("**PASS**", markdown)

    def test_mostly_zero_samples_are_not_a_pass(self) -> None:
        self.record(s=[4.6, 4.7, 4.5])
        code, _, _ = self.cli.compare(self.cli.collect({"s": [0.671, 0, 0, 0, 0, 0, 0, 0, 0]}))
        self.assertEqual(code, 3)

    def test_scenario_missing_from_the_run_is_not_a_pass(self) -> None:
        self.record(kept=[1.0, 1.1, 1.0], gone=[2.0, 2.1, 2.0])
        code, report, markdown = self.cli.compare(self.cli.collect({"kept": [1.0, 1.1, 1.0]}))
        self.assertEqual((code, _status(report, "gone")), (3, "missing"))
        self.assertIn("MISSING", markdown)

    def test_scenario_listed_in_the_contract_must_be_reported(self) -> None:
        contract = {"kept": _measured("xcode-27", 1.0), "gone": _measured("xcode-27", 2.0)}
        code, report, _ = self.cli.compare(self.cli.collect({"kept": [1.0, 1.0]}), contract)
        self.assertEqual((code, _status(report, "gone")), (3, "missing"))

    def test_unusable_samples_are_not_a_pass(self) -> None:
        self.record(s=[4.6, 4.7, 4.5])
        shapes = {
            "empty": [],
            "nan": [4.6, math.nan, 4.5],
            "infinite": [4.6, math.inf, 4.5],
            "all infinite": [math.inf, math.inf],
            "negative": [-1.0, -2.0, -1.0],
        }
        for name, samples in shapes.items():
            with self.subTest(name):
                code, report, _ = self.cli.compare(self.cli.collect({"s": samples}))
                self.assertEqual((code, _status(report, "s")), (3, "not_measured"))

    def test_nan_in_a_snapshot_is_not_a_pass(self) -> None:
        self.record(s=[4.6, 4.7, 4.5])
        path = self.cli.collect({"s": [4.6, 4.7, 4.5]})
        snapshot = json.loads(path.read_text())
        snapshot["metrics"]["s"].update(mean_ms=math.nan, median_ms=math.nan)
        path.write_text(json.dumps(snapshot), encoding="utf-8")
        self.assertEqual(self.cli.compare(path)[0], 3)

    def test_single_sample_is_compared(self) -> None:
        self.record(s=[4.6])
        self.assertEqual(self.cli.compare(self.cli.collect({"s": [4.7]}))[0], 0)
        self.assertEqual(self.cli.compare(self.cli.collect({"s": [46.0]}))[0], 1)

    def test_duplicate_scenario_name_is_refused(self) -> None:
        item = '{"samples_ms":[%s],"mean_ms":%s,"median_ms":%s,"min_ms":%s,"p95_ms":%s,"max_ms":%s}'
        slow, fast = (item % ((v,) * 6) for v in (900, 1))
        path = self.cli.collect({}, raw='{"scenarios":{"s":%s,"s":%s}}' % (slow, fast))
        self.assertEqual(path.name, "collect-failed")

    # --- no trustworthy baseline ----------------------------------------

    def test_metric_without_a_baseline_is_not_a_pass(self) -> None:
        code, report, markdown = self.cli.compare(self.cli.collect({"s": [4.6, 4.7]}))
        self.assertEqual((code, _status(report, "s")), (4, "no_baseline"))
        self.assert_not_ok(markdown, "s")
        self.assertNotIn("**PASS**", markdown)

    def test_pinned_number_without_a_measurement_is_not_trusted(self) -> None:
        contract = {"s": {"median_ms": 6.5, "mean_ms": 6.75, "std_dev_ms": 0.5, "budget_ms": 16.6}}
        for samples in ([6.7, 6.8, 6.6], [700.0, 710.0, 705.0]):
            code, report, _ = self.cli.compare(self.cli.collect({"s": samples}), contract)
            self.assertEqual((code, _status(report, "s")), (4, "no_baseline"))
        self.assertIs(report["comparisons"][0]["over_budget"], True)

    def test_pin_measured_on_another_runner_is_not_used(self) -> None:
        contract = {"s": _measured("macos-26", 1.0)}
        code, report, _ = self.cli.compare(self.cli.collect({"s": [50.0, 51.0]}), contract)
        self.assertEqual((code, _status(report, "s")), (4, "no_baseline"))

    def test_pinned_run_without_provenance_is_refused(self) -> None:
        for field in ("run_id", "commit", "measured_at"):
            contract = {"s": _measured("xcode-27", 1.0, 1.0)}
            contract["s"]["baseline"]["runs"]["xcode-27"][1][field] = None
            with self.subTest(field):
                self.assertEqual(self.cli.compare(self.cli.collect({"s": [1.0]}), contract)[0], 2)

    def test_missing_baseline_file_is_an_error(self) -> None:
        candidate = self.cli.collect({"s": [1.0, 1.0]})
        code = self.cli.run(
            "compare", "--candidate", candidate, "--baseline", self.cli.tmp / "absent.json",
            "--fail-on-regression",
        )
        self.assertEqual(code, 2)

    # --- history ---------------------------------------------------------

    def test_first_recorded_run_becomes_the_baseline(self) -> None:
        first = self.cli.collect({"s": [10.0, 10.1, 10.0]})
        self.assertEqual(self.cli.compare(first)[0], 4)
        self.assertEqual(self.cli.append(first), 0)
        self.assertEqual(self.cli.compare(self.cli.collect({"s": [10.1, 10.0, 10.2]}))[0], 0)
        self.assertEqual(self.cli.compare(self.cli.collect({"s": [20.0, 20.1, 20.2]}))[0], 1)

    def test_regressed_runs_never_become_the_baseline(self) -> None:
        for _ in range(3):
            self.record(s=[10.0, 10.1, 10.0])
        # More regressed runs than the window holds must not empty it either.
        for _ in range(12):
            self.record(s=[20.0, 20.1, 20.2])
        code, report, _ = self.cli.compare(self.cli.collect({"s": [20.0, 20.1, 20.2]}))
        self.assertEqual((code, report["comparisons"][0]["delta_window_pct"]), (1, 101.0))

    def test_unconfirmed_slowdowns_do_not_move_the_baseline(self) -> None:
        for _ in range(3):
            self.record(parse=REAL_PARSE)
        for _ in range(12):
            self.record(parse=REAL_PARSE_BUSY)
        _, report, _ = self.cli.compare(self.cli.collect({"parse": REAL_PARSE}))
        self.assertEqual(report["comparisons"][0]["baseline_ms"], statistics.median(REAL_PARSE))

    def test_unmeasured_runs_never_become_the_baseline(self) -> None:
        self.record(s=REAL_CLAMPED_TO_ZERO)
        code, report, _ = self.cli.compare(self.cli.collect({"s": [5.0, 5.1, 5.0]}))
        self.assertEqual((code, _status(report, "s")), (4, "no_baseline"))

    def test_accepted_slowdown_restarts_the_baseline(self) -> None:
        for _ in range(3):
            self.record(s=[10.0, 10.1, 10.0])
        self.record(s=[20.0, 20.1, 20.2])
        latest = sorted((self.cli.history / "snapshots" / "xcode-27").glob("*.json"))[-1]
        snapshot = json.loads(latest.read_text())
        self.assertEqual(snapshot["verdict"]["metrics"]["s"], "regression")
        snapshot["verdict"]["metrics"]["s"] = "accepted"
        latest.write_text(json.dumps(snapshot), encoding="utf-8")
        self.assertEqual(self.cli.compare(self.cli.collect({"s": [20.0, 20.1, 20.2]}))[0], 0)

    def test_unreadable_history_is_an_error(self) -> None:
        self.record(s=[10.0, 10.1, 10.0])
        directory = self.cli.history / "snapshots" / "xcode-27"
        candidate = self.cli.collect({"s": [10.0, 10.1, 10.0]})
        for name, text in {
            "truncated": '{"suite": "swift_release", "metr',
            "wrong shape": "[]",
            "missing metrics": '{"schema_version": 1, "suite": "swift_release"}',
        }.items():
            broken = directory / "zz_broken.json"
            broken.write_text(text, encoding="utf-8")
            with self.subTest(name):
                self.assertEqual(self.cli.compare(candidate)[0], 2)

    def test_missing_history_directory_is_an_error(self) -> None:
        candidate = self.cli.collect({"s": [1.0, 1.0]})
        code = self.cli.run(
            "compare", "--candidate", candidate, "--perf-data-dir", self.cli.tmp / "absent",
            "--fail-on-regression",
        )
        self.assertEqual(code, 2)

    def test_dashboard_shows_a_run_that_was_not_measured(self) -> None:
        self.record(s=[], other=[0.0003, 0.0003])
        body = (self.cli.history / "dashboard" / "index.html").read_text(encoding="utf-8")
        self.assertIn("not_measured", body)
        self.assertIn("0.0003 ms", body)


# Stands in for the benchmark: records that it ran, then does as it is told.
FAKE_BENCHMARK = """\
import pathlib, shutil, sys, time
log, action, source, output = sys.argv[1:]
with open(log, "a") as stream:
    stream.write("ran\\n")
if action == "hang":
    time.sleep(60)
if action != "nothing":
    shutil.copy(source, output)
sys.exit(7 if action == "crash" else 0)
"""


# Copies prepared runs to where `compare` looks for them.
FAKE_CONTROL = """\
import pathlib, shutil, sys
log, action, source, output = sys.argv[1:]
with open(log, "a") as stream:
    stream.write("control\\n")
pathlib.Path(output).mkdir(exist_ok=True)
for path in sorted(pathlib.Path(source).glob("*.json")):
    if action != "incomplete" or path.name != "previous-3.json":
        shutil.copy(path, output)
sys.exit(7 if action == "crash" else 0)
"""


class RepeatTests(unittest.TestCase):
    """`compare --repeat-command`: a regression fails only when it shows twice."""

    USUAL = [10.0, 10.2, 10.1, 9.9, 10.0]
    SLOWER = [11.6, 11.8, 11.7, 11.5, 11.6]
    TRIPLED = [30.5, 30.9, 30.6, 30.4, 30.7]
    ZEROS = [0.0, 0.0, 0.0]

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.cli = CompareCli(self.tmp)
        self.fake = self.tmp / "fake_benchmark.py"
        self.fake.write_text(FAKE_BENCHMARK, encoding="utf-8")
        self.log = self.tmp / "benchmark-runs"
        self.repeat_path = self.tmp / "repeat.json"
        self.control_args: list[object] = []

    def control(
        self, current: list[dict], previous: list[dict], action: str = "succeed", **changes
    ) -> None:
        """Make the next `gate` able to measure these three runs of each commit."""
        source = self.tmp / "control-source"
        source.mkdir(exist_ok=True)
        for side, runs in (("current", current), ("previous", previous)):
            self.assertEqual(len(runs), 3)
            for i, scenarios in enumerate(runs, 1):
                snapshot = json.loads(self.cli.collect(scenarios).read_text())
                self.cli.count -= 1
                snapshot["commit"] = "previous1"
                if side == "current":
                    snapshot["commit"] = f"commit{self.cli.count + 1:06d}"  # what `gate` collects
                else:
                    snapshot.update(changes)
                (source / f"{side}-{i}.json").write_text(json.dumps(snapshot), encoding="utf-8")
        script = self.tmp / "fake_control.py"
        script.write_text(FAKE_CONTROL, encoding="utf-8")
        output = self.tmp / "control"
        command = [sys.executable, script, self.log, action, source, output]
        self.control_args = ["--control-command", shlex.join(map(str, command)), "--control-dir", output]

    def record(self, **scenarios: list[float]) -> None:
        self.assertEqual(self.cli.append(self.cli.collect(scenarios)), 0)

    def history(self, **scenarios: list[float]) -> None:
        for _ in range(3):
            self.record(**scenarios)

    def gate(self, first: dict, repeat: dict, action: str = "succeed", timeout: float = 30, **changes):
        """Exit code, JSON report, Markdown and stdout of a comparison that may repeat."""
        self.first_path = self.cli.collect(first)
        source = self.cli.collect(repeat)
        snapshot = json.loads(source.read_text())
        snapshot["commit"] = json.loads(self.first_path.read_text())["commit"]
        snapshot.update(changes)
        source.write_text(json.dumps(snapshot), encoding="utf-8")
        command = [sys.executable, self.fake, self.log, action, source, self.repeat_path]
        report, markdown = self.tmp / "report.json", self.tmp / "report.md"
        args = [
            "compare", "--candidate", self.first_path, "--fail-on-regression",
            "--json-out", report, "--markdown-out", markdown,
            "--repeat-command", shlex.join(map(str, command)),
            "--repeat-candidate", self.repeat_path, "--repeat-timeout", timeout,
            *self.control_args,
        ]
        if self.cli.history.exists():
            args += ["--perf-data-dir", self.cli.history]
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            code = self.cli.run(*args)
        return (
            code,
            json.loads(report.read_text()) if report.is_file() else None,
            markdown.read_text() if markdown.is_file() else "",
            stdout.getvalue(),
        )

    def runs(self) -> int:
        return len(self.log.read_text().splitlines()) if self.log.is_file() else 0

    # --- the first run decides -------------------------------------------

    def test_clean_first_run_is_not_repeated(self) -> None:
        self.history(s=self.USUAL)
        code, report, markdown, stdout = self.gate({"s": self.USUAL}, {"s": self.TRIPLED})
        self.assertEqual((code, self.runs()), (0, 0))
        self.assertNotIn("repeat", report)
        self.assertNotIn("::warning::", stdout)
        self.assertNotIn("epeat", markdown)

    def test_slower_within_noise_is_not_repeated(self) -> None:
        self.history(parse=REAL_PARSE)
        code, report, _, _ = self.gate({"parse": REAL_PARSE_BUSY}, {"parse": REAL_PARSE})
        self.assertEqual((code, report["verdict"], self.runs()), (0, "unconfirmed", 0))

    def test_unmeasured_first_run_fails_without_a_repeat(self) -> None:
        self.history(s=self.USUAL, t=self.USUAL)
        for name, first in {"zeros": {"s": self.ZEROS, "t": self.USUAL}, "absent": {"t": self.USUAL}}.items():
            with self.subTest(name):
                code, _, _, _ = self.gate(first, {"s": self.USUAL, "t": self.USUAL})
                self.assertEqual((code, self.runs()), (3, 0))

    def test_first_run_without_a_baseline_is_not_repeated(self) -> None:
        code, _, _, _ = self.gate({"s": self.USUAL}, {"s": self.USUAL})
        self.assertEqual((code, self.runs()), (4, 0))

    def test_first_comparison_that_could_not_run_is_not_repeated(self) -> None:
        self.record(s=self.USUAL)
        (self.cli.history / "snapshots" / "xcode-27" / "zz_broken.json").write_text("[]", encoding="utf-8")
        code, _, _, _ = self.gate({"s": self.TRIPLED}, {"s": self.USUAL})
        self.assertEqual((code, self.runs()), (2, 0))

    # --- the repeat decides ----------------------------------------------

    def test_regression_in_both_runs_fails(self) -> None:
        self.history(s=self.USUAL)
        code, report, markdown, _ = self.gate({"s": self.SLOWER}, {"s": self.SLOWER})
        self.assertEqual((code, self.runs()), (1, 1))
        self.assertEqual((report["repeat"]["verdict"], report["repeat"]["confirmed"]), ("regression", ["s"]))
        self.assertIn("CONFIRMED", markdown)

    def test_regression_the_repeat_does_not_show_passes_with_a_warning(self) -> None:
        self.history(s=self.USUAL)
        code, report, markdown, stdout = self.gate({"s": self.SLOWER}, {"s": self.USUAL})
        self.assertEqual((code, self.runs()), (0, 1))
        self.assertEqual(report["repeat"]["verdict"], "not_confirmed")
        self.assertEqual(report["repeat"]["not_confirmed"], ["s"])
        # The first run's own findings stay in the report next to the repeat's.
        self.assertEqual((report["verdict"], report["repeat"]["report"]["verdict"]), ("regression", "pass"))
        warnings = [line for line in stdout.splitlines() if line.startswith("::warning::")]
        self.assertEqual(len(warnings), 1)
        for text in ("`s`", "+16.00%", "+0.00%"):
            self.assertIn(text, warnings[0])
        for text in ("REGRESSION NOT CONFIRMED", "First run", "Repeat", "11.600 ms", "10.000 ms"):
            self.assertIn(text, markdown)

    def test_repeat_within_noise_does_not_confirm(self) -> None:
        self.history(parse=REAL_PARSE)
        slow = [sample * 1.5 for sample in REAL_PARSE]
        code, report, _, _ = self.gate({"parse": slow}, {"parse": REAL_PARSE_BUSY})
        self.assertEqual((code, report["repeat"]["report"]["verdict"]), (0, "unconfirmed"))

    def test_different_metrics_regressing_do_not_confirm_each_other(self) -> None:
        self.history(a=self.USUAL, b=self.USUAL)
        code, report, _, stdout = self.gate(
            {"a": self.SLOWER, "b": self.USUAL}, {"a": self.USUAL, "b": self.SLOWER}
        )
        # Nor does the one that is new in the repeat earn a third run.
        self.assertEqual((code, self.runs()), (0, 1))
        self.assertEqual(report["repeat"]["not_confirmed"], ["a", "b"])
        self.assertIn("`b`", stdout)

    def test_one_confirmed_metric_fails_whatever_the_others_did(self) -> None:
        self.history(a=self.USUAL, b=self.USUAL)
        code, report, _, _ = self.gate(
            {"a": self.SLOWER, "b": self.SLOWER}, {"a": self.USUAL, "b": self.SLOWER}
        )
        self.assertEqual((code, report["repeat"]["confirmed"]), (1, ["b"]))
        self.assertEqual(report["repeat"]["not_confirmed"], ["a"])

    def test_tripled_time_is_confirmed_by_any_kind_of_regression(self) -> None:
        self.history(s=self.USUAL)
        nearly = [sample * 0.95 for sample in self.TRIPLED]  # below the 3x limit
        for name, first, repeat, expected in (
            ("both over 3x", self.TRIPLED, self.TRIPLED, 1),
            ("over, then just under", self.TRIPLED, nearly, 1),
            ("just under, then over", nearly, self.TRIPLED, 1),
            ("over, then as usual", self.TRIPLED, self.USUAL, 0),
        ):
            with self.subTest(name):
                self.assertEqual(self.gate({"s": first}, {"s": repeat})[0], expected)

    def test_cumulative_drift_must_show_in_both_runs(self) -> None:
        # Each run is about 3% slower than the last, so no single step reaches 10%.
        for i in range(4):
            self.record(s=[4.0 * 1.03**i] * 5)
        drifted, usual = [4.0 * 1.03**4] * 5, [4.0 * 1.03**2] * 5
        code, report, _, _ = self.gate({"s": drifted}, {"s": drifted})
        row = report["comparisons"][0]
        self.assertLess(row["delta_window_pct"], 10)
        self.assertGreater(row["cumulative_drift_pct"], 12)
        self.assertEqual(code, 1)
        self.assertEqual(self.gate({"s": drifted}, {"s": usual})[0], 0)

    # --- a repeat that proves nothing ------------------------------------

    def test_repeat_missing_a_metric_fails(self) -> None:
        self.history(a=self.USUAL, b=self.USUAL)
        first = {"a": self.SLOWER, "b": self.USUAL}
        for name, repeat in {
            "the regressed one is absent": {"b": self.USUAL},
            "the regressed one is unmeasured": {"a": self.ZEROS, "b": self.USUAL},
            "another one is absent": {"a": self.USUAL},
            "another one is unmeasured": {"a": self.USUAL, "b": self.ZEROS},
        }.items():
            with self.subTest(name):
                code, report, _, _ = self.gate(first, repeat)
                self.assertEqual((code, report["repeat"]["verdict"]), (3, "not_measured"))

    def test_metric_only_the_first_run_knows_must_be_repeated(self) -> None:
        # Not in the history yet, so nothing but the first run expects it.
        self.history(a=self.USUAL)
        code, report, _, _ = self.gate({"a": self.SLOWER, "new": self.USUAL}, {"a": self.USUAL})
        self.assertEqual((code, report["repeat"]["unmeasured"]), (3, ["new"]))

    def test_repeat_cannot_excuse_a_metric_the_first_run_did_not_measure(self) -> None:
        # Exit 1 outranks exit 3, so the first run's gap is easy to lose here.
        self.history(a=self.USUAL, b=self.USUAL)
        code, report, _, _ = self.gate(
            {"a": self.SLOWER, "b": self.ZEROS}, {"a": self.USUAL, "b": self.USUAL}
        )
        self.assertEqual((code, report["repeat"]["unmeasured"]), (3, ["b"]))

    def test_metric_without_a_baseline_still_warns_after_a_repeat(self) -> None:
        self.history(a=self.USUAL)
        runs = {"a": self.USUAL, "new": self.USUAL}
        code, _, _, stdout = self.gate({**runs, "a": self.SLOWER}, runs)
        self.assertEqual(code, 4)
        self.assertIn("::warning::", stdout)

    def test_repeat_that_did_not_run_fails(self) -> None:
        self.history(s=self.USUAL)
        # What an earlier attempt left behind must not be read as this repeat.
        self.repeat_path.write_text(self.cli.collect({"s": self.USUAL}).read_text(), encoding="utf-8")
        for name, options in {
            "crashed after writing": {"action": "crash"},
            "wrote nothing": {"action": "nothing"},
            "timed out": {"action": "hang", "timeout": 1},
            "another runner": {"runner": "macos-26"},
            "another commit": {"commit": "f" * 40},
            "another suite": {"suite": "rust_core"},
            "unusable": {"metrics": {}},
        }.items():
            with self.subTest(name):
                code, report, markdown, _ = self.gate({"s": self.SLOWER}, {"s": self.USUAL}, **options)
                self.assertEqual((code, report["repeat"]["verdict"]), (2, "not_repeated"))
                self.assertIn("REPEAT COULD NOT RUN", markdown)
                self.assertIn("11.600 ms", markdown)

    def test_missing_repeat_command_fails(self) -> None:
        self.history(s=self.USUAL)
        code = self.cli.run(
            "compare", "--candidate", self.cli.collect({"s": self.SLOWER}), "--fail-on-regression",
            "--perf-data-dir", self.cli.history, "--repeat-command", self.tmp / "no-such-program",
            "--repeat-candidate", self.repeat_path,
        )
        self.assertEqual(code, 2)

    def test_incomplete_repeat_arguments_are_refused(self) -> None:
        self.history(s=self.USUAL)
        candidate = self.cli.collect({"s": self.USUAL})
        for extra in (
            ["--repeat-command", "true"],
            ["--repeat-candidate", self.repeat_path],
            ["--repeat-command", ""],
            ["--repeat-command", "", "--repeat-candidate", self.repeat_path],
            ["--repeat-command", "true", "--repeat-candidate", candidate],
        ):
            with self.subTest(extra):
                code = self.cli.run(
                    "compare", "--candidate", candidate, "--perf-data-dir", self.cli.history,
                    "--fail-on-regression", *extra,
                )
                self.assertEqual(code, 2)
                self.assertTrue(candidate.is_file())

    # --- the previous commit on the same machine --------------------------

    def test_a_slow_machine_is_told_from_slower_code(self) -> None:
        self.history(s=self.USUAL)
        slow, usual = {"s": self.SLOWER}, {"s": self.USUAL}
        slower_still = {"s": [sample * 1.2 for sample in self.SLOWER]}
        for name, current, previous, expected in (
            ("both commits are slow", [slow] * 3, [slow] * 3, 0),
            ("only this commit is slow", [slow] * 3, [usual] * 3, 1),
            ("both are, and this one is slower still", [slower_still] * 3, [slow] * 3, 1),
            ("a slow spell hit one run of this commit", [slower_still, slow, slow], [slow] * 3, 0),
            ("a slow spell hid behind two runs of the other", [slow] * 3, [slow, slow, usual], 1),
        ):
            with self.subTest(name):
                self.control(current, previous)
                code, report, markdown, stdout = self.gate(slow, slow)
                self.assertEqual(code, expected)
                settled = report["repeat"]
                self.assertEqual(settled["verdict"], "regression" if expected else "slow_machine")
                self.assertEqual(settled["confirmed"], ["s"] if expected else [])
                self.assertEqual("::warning::" in stdout, expected == 0)
                self.assertIn("REGRESSION CONFIRMED" if expected else "SLOW MACHINE", markdown)

    def test_control_runs_only_for_a_confirmed_regression(self) -> None:
        self.history(s=self.USUAL)
        slow, usual = {"s": self.SLOWER}, {"s": self.USUAL}
        for first, repeat, runs in ((usual, slow, 0), (slow, usual, 1), (slow, slow, 2)):
            with self.subTest(runs=runs):
                self.log.unlink(missing_ok=True)
                self.control([slow] * 3, [slow] * 3)
                self.assertEqual(self.gate(first, repeat)[0], 0)
                self.assertEqual(self.runs(), runs)

    def test_one_slower_metric_fails_whatever_the_machine_did_to_the_others(self) -> None:
        self.history(a=self.USUAL, b=self.USUAL)
        both = {"a": self.SLOWER, "b": self.SLOWER}
        self.control([both] * 3, [{"a": self.SLOWER, "b": self.USUAL}] * 3)
        code, report, _, _ = self.gate(both, both)
        self.assertEqual((code, report["repeat"]["confirmed"]), (1, ["b"]))

    def test_cumulative_drift_is_not_excused_by_the_previous_commit(self) -> None:
        for i in range(4):
            self.record(s=[4.0 * 1.03**i] * 5)
        drifted, before = {"s": [4.0 * 1.03**4] * 5}, {"s": [4.0 * 1.03**3] * 5}
        self.control([drifted] * 3, [before] * 3)
        code, report, markdown, _ = self.gate(drifted, drifted)
        self.assertEqual((code, report["repeat"]["confirmed"]), (1, ["s"]))
        self.assertIn("Drift over many commits", markdown)

    def test_control_cannot_excuse_a_metric_that_was_not_measured(self) -> None:
        self.history(a=self.USUAL, b=self.USUAL)
        slow = {"a": self.SLOWER, "b": self.USUAL}
        self.control([slow] * 3, [slow] * 3)
        code, report, _, _ = self.gate(slow, {"a": self.SLOWER})
        self.assertEqual((code, report["repeat"]["verdict"]), (3, "not_measured"))

    def test_regression_stands_when_the_control_proves_nothing(self) -> None:
        self.history(s=self.USUAL)
        slow = {"s": self.SLOWER}
        for name, previous, options in (
            ("crashed after writing", slow, {"action": "crash"}),
            ("a run is missing", slow, {"action": "incomplete"}),
            ("another runner", slow, {"runner": "macos-26"}),
            ("the same commit twice", slow, {"commit": "filled in below"}),
            ("the metric is absent", {"t": self.SLOWER}, {}),
            ("the metric is unmeasured", {"s": self.ZEROS}, {}),
        ):
            with self.subTest(name):
                if "commit" in options:
                    options = {"commit": f"commit{self.cli.count + 1:06d}"}
                self.control([slow] * 3, [previous] * 3, **options)
                code, report, markdown, stdout = self.gate(slow, slow)
                self.assertEqual((code, report["repeat"]["confirmed"]), (1, ["s"]))
                self.assertTrue(report["repeat"]["control"]["error"])
                self.assertIn("the regression stands", markdown)
                self.assertIn("::warning::", stdout)

    def test_incomplete_control_arguments_are_refused(self) -> None:
        self.history(s=self.USUAL)
        candidate = self.cli.collect({"s": self.USUAL})
        repeat = ["--repeat-command", "true", "--repeat-candidate", self.repeat_path]
        for extra in (
            [*repeat, "--control-command", "true"],
            [*repeat, "--control-dir", self.tmp],
            [*repeat, "--control-command", "", "--control-dir", self.tmp],
            ["--control-command", "true", "--control-dir", self.tmp],
        ):
            with self.subTest(extra):
                code = self.cli.run(
                    "compare", "--candidate", candidate, "--perf-data-dir", self.cli.history, *extra
                )
                self.assertEqual(code, 2)

    # --- what reaches the history ----------------------------------------

    def test_repeat_never_reaches_the_baseline(self) -> None:
        self.history(s=self.USUAL)
        faster = [9.0, 9.1, 9.0, 9.2, 9.1]
        self.assertEqual(self.gate({"s": self.SLOWER}, {"s": faster})[0], 0)
        # CI publishes the first run's file, which the repeat must leave alone.
        published = json.loads(self.first_path.read_text())
        self.assertEqual(published["metrics"]["s"]["median_ms"], 11.6)
        self.assertEqual(self.cli.append(self.first_path), 0)
        index = json.loads((self.cli.history / "index.json").read_text())
        self.assertEqual(index["entries"][-1]["status"], "regression")
        _, report, _ = self.cli.compare(self.cli.collect({"s": self.USUAL}))
        row = report["comparisons"][0]
        self.assertEqual((row["baseline_ms"], row["baseline_runs"]), (10.0, 3))


class TrendStoreTests(unittest.TestCase):
    def test_simulated_15_percent_cumulative_regression_triggers_alert(self) -> None:
        # Simulate 5 commits each creeping +3% latency on stage3_html (below single-step 10% threshold)
        # followed by the candidate commit at +15.9% cumulative over the rolling window start.
        base = 4.00
        history = [
            _make_rust_snapshot(f"commit000{i}", f"2026-12-0{i+1}T00:00:00Z", base * (1.03 ** i))
            for i in range(5)
        ]
        candidate = _make_rust_snapshot(
            "commit0005", "2026-12-06T00:00:00Z", base * (1.03 ** 5)
        )

        report = trend_store.compare_snapshot(candidate, history)
        self.assertTrue(
            report["has_regression"],
            "15% cumulative latency creep across commits must trigger a statistical regression alert",
        )
        regressed_names = [r["metric"] for r in report["regressions"]]
        self.assertEqual(regressed_names, ["stage3_html"])
        stage3 = next(c for c in report["comparisons"] if c["metric"] == "stage3_html")
        self.assertGreaterEqual(stage3["cumulative_drift_pct"], 15.0)
        self.assertGreaterEqual(stage3["z_score"], 1.96)

        md = trend_store.format_comparison_markdown(report)
        self.assertIn("REGRESSION DETECTED", md)
        self.assertIn("stage3_html", md)

    def test_stable_rolling_window_passes_without_false_positive(self) -> None:
        history = [
            _make_rust_snapshot(f"c{i:04d}", f"2026-12-{i+1:02d}T00:00:00Z", 4.00 + (i % 2) * 0.04)
            for i in range(10)
        ]
        candidate = _make_rust_snapshot("c0010", "2026-12-11T00:00:00Z", 4.05)

        report = trend_store.compare_snapshot(candidate, history)
        self.assertFalse(report["has_regression"])
        self.assertEqual(report["window_size"], 10)
        self.assertEqual(report["baseline_source"], "rolling_window")

    def test_append_and_rolling_window_and_dashboard_generation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            perf_dir = Path(tmp) / "perf-data"
            for i in range(12):
                snap = _make_rust_snapshot(f"sha{i:09d}", f"2026-12-{i+1:02d}T00:00:00Z", 4.00)
                trend_store.append_snapshot(perf_dir, snap)

            window = trend_store.load_rolling_window(perf_dir, "macos-26", "rust_core", window=10)
            self.assertEqual(len(window), 10)
            self.assertEqual(window[0]["commit"], "sha000000002")
            self.assertEqual(window[-1]["commit"], "sha000000011")

            dashboard = perf_dir / "dashboard" / "index.html"
            self.assertTrue(dashboard.is_file())
            html_body = dashboard.read_text(encoding="utf-8")
            self.assertIn("MarkDev Performance &amp; Conformance Trend Dashboard", html_body)
            self.assertIn("sha000000011"[:10], html_body)

    def test_collect_swift_snapshot_normalizes_scenarios(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            raw_path = Path(tmp) / "swift-bench.json"
            raw_path.write_text(
                json.dumps(
                    {
                        "schema_version": 1,
                        "configuration": "Release",
                        "abi_version": 3,
                        "scenarios": {
                            "keystroke_10k_lines": {
                                "name": "keystroke_10k_lines",
                                "samples_ms": [4.1, 4.3, 4.2, 4.4, 4.2],
                                "min_ms": 4.1,
                                "median_ms": 4.2,
                                "mean_ms": 4.24,
                                "p95_ms": 4.4,
                                "max_ms": 4.4,
                            }
                        },
                    }
                ),
                encoding="utf-8",
            )
            snap = trend_store.collect_swift_snapshot(raw_path, "xcode-27", "abc123def456")
            self.assertEqual(snap["suite"], "swift_release")
            self.assertEqual(snap["runner"], "xcode-27")
            self.assertIn("keystroke_10k_lines", snap["metrics"])
            self.assertGreater(snap["metrics"]["keystroke_10k_lines"]["std_dev_ms"], 0.0)

    def test_collect_rust_snapshot_records_commonmark_and_gfm_spec_summaries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            criterion_dir = tmp_path / "criterion"
            for group, bench in trend_store.RUST_STAGE_BENCH_MAP.values():
                est_dir = criterion_dir / group / bench / "new"
                est_dir.mkdir(parents=True, exist_ok=True)
                (est_dir / "estimates.json").write_text(
                    json.dumps(
                        {
                            "mean": {"point_estimate": 2_500_000.0},
                            "median": {"point_estimate": 2_450_000.0},
                            "std_dev": {"point_estimate": 50_000.0},
                        }
                    ),
                    encoding="utf-8",
                )
            spec_dir = tmp_path / "spec-results"
            spec_dir.mkdir(parents=True, exist_ok=True)
            (spec_dir / "commonmark-0.31.2.json").write_text(
                json.dumps(
                    {
                        "spec": "commonmark-0.31.2",
                        "total": 652,
                        "pass": 508,
                        "policy_deviation": 144,
                        "xfail": 0,
                    }
                ),
                encoding="utf-8",
            )
            (spec_dir / "gfm-0.29.json").write_text(
                json.dumps(
                    {
                        "spec": "gfm-0.29",
                        "total": 672,
                        "pass": 506,
                        "policy_deviation": 166,
                        "xfail": 0,
                    }
                ),
                encoding="utf-8",
            )
            conformance_dir = Path(__file__).resolve().parents[2] / "contracts" / "conformance"
            out_path = tmp_path / "rust-snapshot.json"
            rc = trend_store.main(
                [
                    "collect-rust",
                    "--criterion-dir",
                    str(criterion_dir),
                    "--conformance-dir",
                    str(conformance_dir),
                    "--spec-results-dir",
                    str(spec_dir),
                    "--runner",
                    "macos-26",
                    "--commit",
                    "deadbeef1234",
                    "--output",
                    str(out_path),
                ]
            )
            self.assertEqual(rc, 0)
            snap = json.loads(out_path.read_text(encoding="utf-8"))
            trend_store.validate_snapshot(snap)
            conf = snap["conformance"]
            self.assertEqual(
                conf["commonmark_0_31_2"],
                {"total": 652, "pass": 508, "policy_deviation": 144, "xfail": 0},
            )
            self.assertEqual(
                conf["gfm_0_29"],
                {"total": 672, "pass": 506, "policy_deviation": 166, "xfail": 0},
            )
            self.assertGreaterEqual(conf["commonmark_gfm_obsidian"]["total"], 22)
            report = trend_store.compare_snapshot(snap, [])
            md = trend_store.format_comparison_markdown(report)
            self.assertIn("CommonMark 0.31.2", md)
            self.assertIn("GFM 0.29", md)

    def test_collect_corpus_append_and_dashboard_displays_mermaid_metrics(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            report_path = tmp_path / "corpus-report.json"
            report_path.write_text(
                json.dumps(
                    {
                        "roots": [
                            {"name": "MarkDev", "files": 43, "bytes": 180000, "lines": 2600},
                            {"name": "Portfolio-VBCR", "files": 106, "bytes": 900000, "lines": 15000},
                        ],
                        "summary": {
                            "files_scanned": 149,
                            "total_bytes": 1080000,
                            "total_lines": 17600,
                            "fallback_syntect_enabled": True,
                            "obsidian": {
                                "parse_errors": 0,
                                "html_errors": 0,
                                "total_parse_ms": 112.5,
                                "p95_parse_ms": 2.4,
                                "max_parse_ms": 14.0,
                                "total_html_ms": 420.25,
                                "p95_html_ms": 8.1,
                                "max_html_ms": 55.0,
                            },
                            "strict_gfm": {
                                "parse_errors": 0,
                                "html_errors": 0,
                                "total_parse_ms": 80.1,
                                "p95_parse_ms": 1.8,
                                "max_parse_ms": 10.2,
                                "total_html_ms": 310.75,
                                "p95_html_ms": 6.0,
                                "max_html_ms": 40.0,
                            },
                            "code_blocks": {
                                "total_fenced_non_text": 120,
                                "highlighted": 120,
                                "unhighlighted": 0,
                            },
                            "mermaid": {
                                "total_blocks": 71,
                                "rendered_svgs": 69,
                                "unsupported_diagrams": 0,
                                "fallback_banners": 2,
                                "rendered_by_kind": {"flowchart": 58, "sequence": 10, "state": 1},
                                "fallbacks_by_error": {"parse": 2},
                            },
                        },
                        "slowest_files": [],
                        "errors": [],
                        "mermaid_failures": [],
                    }
                ),
                encoding="utf-8",
            )

            snap_path = tmp_path / "corpus-snap.json"
            rc = trend_store.main(
                [
                    "collect-corpus",
                    "--input",
                    str(report_path),
                    "--runner",
                    "ubuntu-latest",
                    "--commit",
                    "deadbeef12345678",
                    "--output",
                    str(snap_path),
                ]
            )
            self.assertEqual(rc, 0)
            snap = trend_store.read_json(snap_path)
            self.assertEqual(snap["suite"], "corpus")
            self.assertEqual(snap["corpus"]["mermaid"]["total_blocks"], 71)
            self.assertEqual(snap["corpus"]["mermaid"]["rendered_svgs"], 69)
            self.assertEqual(snap["corpus"]["mermaid"]["fallback_banners"], 2)
            self.assertEqual(snap["corpus"]["mermaid"]["unsupported_diagrams"], 0)
            self.assertEqual(snap["metrics"]["obsidian_html"]["median_ms"], 420.25)

            perf_dir = tmp_path / "perf-data"
            out_path = trend_store.append_snapshot(perf_dir, snap)
            self.assertTrue(out_path.is_file())

            html_body = trend_store.render_dashboard_html(perf_dir)
            self.assertIn("Corpus / Mermaid", html_body)
            self.assertIn("69 pass / 2 fallback / 0 unsupported (71 total)", html_body)
            self.assertIn("MarkDev, Portfolio-VBCR", html_body)

    def test_corpus_workload_guard_rejects_mermaid_block_count_shift(self) -> None:
        # Even when total_bytes changes by < 2%, adding Mermaid diagrams (e.g. 14 -> 17,
        # +21.4%) changes the rendering workload and must not compare against old baselines.
        def _corpus_snap(commit: str, total_bytes: int, mermaid_blocks: int, html_ms: float) -> dict:
            return {
                "schema_version": 1,
                "suite": "corpus",
                "runner": "macos-26",
                "commit": commit,
                "timestamp": "2026-12-27T01:35:22Z",
                "metrics": {
                    "obsidian_html": {
                        "mean_ms": html_ms,
                        "median_ms": html_ms,
                        "std_dev_ms": 0.0,
                        "sample_count": 1,
                    },
                },
                "corpus": {
                    "files_scanned": 51 if mermaid_blocks > 14 else 50,
                    "total_bytes": total_bytes,
                    "total_lines": 4000,
                    "errors": 0,
                    "mermaid": {
                        "total_blocks": mermaid_blocks,
                        "rendered_svgs": mermaid_blocks,
                        "unsupported_diagrams": 0,
                        "fallback_banners": 0,
                    },
                },
            }

        history = [_corpus_snap("base0001", 246389, 14, 11.29)]
        shifted = _corpus_snap("cand0001", 250978, 17, 21.48)
        same = _corpus_snap("cand0002", 248000, 14, 21.48)

        shifted_report = trend_store.compare_snapshot(shifted, history)
        self.assertEqual(shifted_report["verdict"], "no_baseline")
        self.assertEqual(shifted_report["comparisons"][0]["baseline_runs"], 0)

        same_report = trend_store.compare_snapshot(same, history)
        self.assertEqual(same_report["verdict"], "regression")
        self.assertEqual(same_report["comparisons"][0]["baseline_runs"], 1)



class CiWorkflowTests(unittest.TestCase):
    """CI enforces statistical performance trend gates on pull requests."""

    def test_pull_request_comparisons_fail_on_regression(self) -> None:
        workflows = Path(__file__).resolve().parents[2] / ".github" / "workflows"
        workflow = (workflows / "ci.yml").read_text(encoding="utf-8")
        compare_steps = workflow.count("trend_store.py compare")
        self.assertEqual(compare_steps, 3, "expected the Rust, corpus, and Swift compare steps")
        self.assertEqual(
            workflow.count("--fail-on-regression"),
            3,
            "rust-checks (Rust + corpus) and macos-app must pass --fail-on-regression",
        )
        self.assertIn("just bench-corpus-repeat", workflow)
        corpus_workflow = (workflows / "corpus.yml").read_text(encoding="utf-8")
        self.assertEqual(corpus_workflow.count("trend_store.py compare"), 1)
        self.assertEqual(corpus_workflow.count("--fail-on-regression"), 1)

    def test_a_slower_benchmark_does_not_keep_the_app_from_being_built(self) -> None:
        workflow = (
            Path(__file__).resolve().parents[2] / ".github" / "workflows" / "ci.yml"
        ).read_text(encoding="utf-8")
        rust, rest = workflow.split("\n  macos-app:\n")
        app, compat = rest.split("\n  macos-15-compat:\n")
        # The marker comes after everything that can fail except the comparison.
        steps = [line.strip() for line in rust.splitlines() if line.startswith("      - ")]
        marker = steps.index("- name: Record that the checks passed")
        self.assertEqual(
            steps[marker + 1 :],
            [
                "- name: Compare against rolling 10-commit baseline window",
                "- name: Compare corpus against rolling 10-commit baseline window",
                "- name: Upload Rust benchmark and Criterion artifacts",
            ],
        )
        self.assertNotIn("continue-on-error", workflow)
        runners = re.search(r"runner: \[(.+)\]", rust).group(1).split(", ")
        self.assertEqual(len(runners), 2)
        for runner in runners:
            output = "checked_" + runner.replace("-", "_")
            self.assertIn(f"{output}: ${{{{ steps.checked.outputs.{output} }}}}", rust)
            self.assertIn(f"needs.rust-checks.outputs.{output} == 'true'", app)
        self.assertIn("needs.macos-app.result == 'success'", compat)

    def test_cli_exits_one_on_simulated_rust_and_swift_regressions(self) -> None:
        # A baseline of its own: this checks the gate, not which of the repository's
        # metrics happen to have been measured so far.
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            baseline_path = tmp_dir / "baseline.json"
            baseline_path.write_text(
                json.dumps(
                    {
                        "rust_stages": {
                            "stage1_parse": _measured("macos-26", 2.6, 2.5, 2.6),
                            "stage3_html": _measured("macos-26", 4.3, 4.2, 4.4),
                        },
                        "swift_release_scenarios": {
                            "open_table_heavy_10k_lines": _measured("xcode-27", 19.0, 18.5, 19.5)
                        },
                    }
                ),
                encoding="utf-8",
            )
            rust_cand = tmp_dir / "rust-cand.json"
            rust_cand.write_text(
                json.dumps(_make_rust_snapshot("reg0001", "2026-12-18T00:00:00Z", 9.00)),
                encoding="utf-8",
            )
            rust_code = trend_store.main(
                [
                    "compare",
                    "--candidate",
                    str(rust_cand),
                    "--baseline",
                    str(baseline_path),
                    "--fail-on-regression",
                ]
            )
            self.assertEqual(rust_code, 1, "simulated Rust regression must exit 1")

            swift_cand = tmp_dir / "swift-cand.json"
            swift_cand.write_text(
                json.dumps(
                    {
                        "schema_version": 1,
                        "suite": "swift_release",
                        "runner": "xcode-27",
                        "commit": "reg0002",
                        "timestamp": "2026-12-18T00:00:00Z",
                        "metrics": {
                            "open_table_heavy_10k_lines": {
                                "mean_ms": 40.0,
                                "median_ms": 40.0,
                                "std_dev_ms": 0.5,
                                "p95_ms": 41.0,
                                "min_ms": 39.0,
                                "max_ms": 41.5,
                                "sample_count": 5,
                            }
                        },
                    }
                ),
                encoding="utf-8",
            )
            swift_code = trend_store.main(
                [
                    "compare",
                    "--candidate",
                    str(swift_cand),
                    "--baseline",
                    str(baseline_path),
                    "--fail-on-regression",
                ]
            )
            self.assertEqual(swift_code, 1, "simulated Swift regression must exit 1")

    def test_every_pinned_number_has_a_recorded_measurement(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        manifest = trend_store.read_json(repo_root / "contracts" / "perf" / "baseline.json")
        runners = {
            "rust_stages": {"macos-26", "macos-26-intel"},
            "swift_release_scenarios": {"xcode-27"},
        }
        for section, allowed in runners.items():
            for name, entry in manifest[section].items():
                with self.subTest(metric=name):
                    # A number outside `baseline.runs` would have no provenance.
                    self.assertLessEqual(set(entry), {"description", "budget_ms", "baseline"})
                    baseline = entry["baseline"]
                    self.assertEqual(
                        baseline["status"],
                        "measured",
                        f"{section}.{name} must not remain awaiting_measurement",
                    )
                    self.assertTrue(baseline["evidence"])
                    self.assertEqual(set(baseline["runs"]), allowed)
                    for runner, runs in baseline["runs"].items():
                        # Raises when a run lacks its run ID, commit, date or value.
                        self.assertEqual(len(trend_store._pinned_runs(entry, runner)[0]), len(runs))
                        self.assertEqual(len({run["run_id"] for run in runs}), len(runs))

    def test_repository_baseline_catches_a_slower_highlighter_on_each_runner(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        manifest = trend_store.read_json(repo_root / "contracts" / "perf" / "baseline.json")
        # The previous pin, 1.85 ms, let the highlighter slow down tenfold unnoticed.
        # macos-26-intel is no longer in GROSS_ONLY_RUNNERS, so a 2x slowdown is
        # flagged for repeat + control verification on both runners.
        self.assertNotIn("macos-26-intel", trend_store.GROSS_ONLY_RUNNERS)
        self.assertIn("macos-26-intel", trend_store.CONTROL_VERIFIED_RUNNERS)
        for runner, usual in (("macos-26", 0.185), ("macos-26-intel", 0.326)):
            for factor, expected in ((1.0, "ok"), (2.0, "regression")):
                snapshot = _make_rust_snapshot("c", "2026-12-22T00:00:00Z", 4.0, runner=runner)
                snapshot["metrics"] = {
                    "stage4_highlight": {
                        "mean_ms": usual * factor, "median_ms": usual * factor,
                        "min_ms": usual * factor * 0.97, "std_dev_ms": 0.004, "sample_count": 30,
                    }
                }
                with self.subTest(runner=runner, factor=factor):
                    report = trend_store.compare_snapshot(snapshot, [], manifest)
                    self.assertEqual(_status(report, "stage4_highlight"), expected)

    def test_real_intel_runs_of_unchanged_code_do_not_fail_without_control_command(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        manifest = trend_store.read_json(repo_root / "contracts" / "perf" / "baseline.json")
        # (stage2, stage4) medians and fastest-sample changes, first run then repeat.
        # The parser and highlighter were the same code in all three jobs.
        jobs = {
            51467748240: (((0.000347, 5.14), (0.3593, 6.57)), ((0.000352, 1.61), (0.4004, 5.52))),
            51471134691: (((0.000371, 3.22), (0.3694, 11.50)), ((0.00041, 24.12), (0.5362, 44.96))),
            51516313002: (((0.000516, 48.23), (0.4575, 20.28)), ((0.000474, 33.44), (0.3787, 3.33))),
        }
        for run_id, attempts in jobs.items():
            for attempt, measured in zip(("first", "repeat"), attempts):
                with self.subTest(run=run_id, attempt=attempt):
                    report = self._compare_on("macos-26-intel", manifest, *measured, gross_only=True)
                    self.assertFalse(report["has_regression"])
                    self.assertIn(report["verdict"], {"pass", "unconfirmed"})
        # A slowdown that is let through without control verification is still named.
        report = self._compare_on("macos-26-intel", manifest, *jobs[51516313002][0], gross_only=True)
        reasons = {row["metric"]: row["reason"] for row in report["comparisons"]}
        self.assertIn("+63%, but this runner is too uneven", reasons["stage2_incremental"])
        self.assertIn("+41%, but this runner is too uneven", reasons["stage4_highlight"])
        self.assertIn("too uneven", trend_store.format_comparison_markdown(report))
        # The same figures still fail on Apple silicon.
        limits = {
            "stage2_incremental": _measured("macos-26", 0.000316, 0.000318, 0.000315, 0.000368),
            "stage4_highlight": _measured("macos-26", 0.3256, 0.3252, 0.3233, 0.343),
        }
        report = self._compare_on("macos-26", {"rust_stages": limits}, *jobs[51516313002][0])
        self.assertTrue(report["has_regression"])

    def test_intel_sub_3x_regression_uses_control_verification_in_cli(self) -> None:
        # Sub-3x Intel regressions require same-machine control verification when
        # --control-command is provided: slow machine -> exit 0, slower code -> exit 1.
        # Without --control-command, sub-3x stays unconfirmed while >= 3x fails.
        for name, control_prev_ms, expected_code, expected_verdict in (
            ("same-machine slow runner clears sub-3x", 15.0, 0, "slow_machine"),
            ("slower candidate fails sub-3x", 10.0, 1, "regression"),
        ):
            with self.subTest(name), tempfile.TemporaryDirectory() as tmp:
                tmp_dir = Path(tmp)
                baseline_path = tmp_dir / "baseline.json"
                baseline_path.write_text(
                    json.dumps(
                        {"rust_stages": {"stage4_highlight": _measured("macos-26-intel", 10.0, 10.1, 9.9)}}
                    ),
                    encoding="utf-8",
                )
                candidate = {
                    "schema_version": 1,
                    "suite": "rust_core",
                    "runner": "macos-26-intel",
                    "commit": "cand0001",
                    "timestamp": "2026-12-24T00:00:00Z",
                    "metrics": {
                        "stage4_highlight": {
                            "mean_ms": 15.0, "median_ms": 15.0, "min_ms": 14.8,
                            "std_dev_ms": 0.1, "sample_count": 30,
                        }
                    },
                }
                prev_snap = {
                    **candidate,
                    "commit": "prev0001",
                    "metrics": {
                        "stage4_highlight": {
                            "mean_ms": control_prev_ms, "median_ms": control_prev_ms,
                            "min_ms": control_prev_ms * 0.98, "std_dev_ms": 0.1, "sample_count": 30,
                        }
                    },
                }
                cand_path = tmp_dir / "cand.json"
                repeat_path = tmp_dir / "repeat.json"
                prev_path = tmp_dir / "prev.json"
                control_dir = tmp_dir / "control"
                report_path = tmp_dir / "report.json"
                cand_path.write_text(json.dumps(candidate), encoding="utf-8")
                prev_path.write_text(json.dumps(prev_snap), encoding="utf-8")

                repeat_script = tmp_dir / "repeat.py"
                repeat_script.write_text(
                    f"import shutil; shutil.copyfile({str(cand_path)!r}, {str(repeat_path)!r})\n",
                    encoding="utf-8",
                )
                control_script = tmp_dir / "control.py"
                control_script.write_text(
                    "import pathlib, shutil\n"
                    f"d = pathlib.Path({str(control_dir)!r}); d.mkdir(parents=True, exist_ok=True)\n"
                    "for i in range(1, 4):\n"
                    f"    shutil.copyfile({str(cand_path)!r}, d / f'current-{{i}}.json')\n"
                    f"    shutil.copyfile({str(prev_path)!r}, d / f'previous-{{i}}.json')\n",
                    encoding="utf-8",
                )
                code = trend_store.main(
                    [
                        "compare",
                        "--candidate", str(cand_path),
                        "--baseline", str(baseline_path),
                        "--json-out", str(report_path),
                        "--repeat-candidate", str(repeat_path),
                        "--repeat-command", f"{sys.executable} {repeat_script}",
                        "--control-dir", str(control_dir),
                        "--control-command", f"{sys.executable} {control_script}",
                        "--fail-on-regression",
                    ]
                )
                report = json.loads(report_path.read_text(encoding="utf-8"))
                self.assertEqual(code, expected_code)
                self.assertEqual(report["repeat"]["verdict"], expected_verdict)

        # Without --control-command: sub-3x is unconfirmed (exit 0), >= 3x fails (exit 1).
        for factor, expected_code in ((2.0, 0), (3.1, 1)):
            with self.subTest(no_control_factor=factor), tempfile.TemporaryDirectory() as tmp:
                tmp_dir = Path(tmp)
                baseline_path = tmp_dir / "baseline.json"
                baseline_path.write_text(
                    json.dumps(
                        {"rust_stages": {"stage4_highlight": _measured("macos-26-intel", 10.0, 10.1, 9.9)}}
                    ),
                    encoding="utf-8",
                )
                cand_path = tmp_dir / "cand.json"
                cand_path.write_text(
                    json.dumps(
                        {
                            "schema_version": 1,
                            "suite": "rust_core",
                            "runner": "macos-26-intel",
                            "commit": "cand0002",
                            "timestamp": "2026-12-24T00:00:00Z",
                            "metrics": {
                                "stage4_highlight": {
                                    "mean_ms": 10.0 * factor, "median_ms": 10.0 * factor,
                                    "min_ms": 9.8 * factor, "std_dev_ms": 0.1, "sample_count": 30,
                                }
                            },
                        }
                    ),
                    encoding="utf-8",
                )
                code = trend_store.main(
                    [
                        "compare",
                        "--candidate", str(cand_path),
                        "--baseline", str(baseline_path),
                        "--fail-on-regression",
                    ]
                )
                self.assertEqual(code, expected_code)

    def test_intel_control_failure_leaves_sub_3x_unconfirmed_but_fails_gross(self) -> None:
        # When --control-command fails (e.g. bench-core-control refuses because
        # core/benches changed), a CONTROL_VERIFIED_RUNNERS runner has no control
        # verification: sub-3x slowdowns must stay unconfirmed (exit 0), while
        # gross (>= 3x) regressions still fail (exit 1). Non-control-verified
        # runners like macos-26 still fail safe on sub-3x when control fails.
        cases = (
            ("intel sub-3x control error", "macos-26-intel", 1.5, 0, "unconfirmed", []),
            ("intel gross >=3x control error", "macos-26-intel", 3.1, 1, "regression", ["stage4_highlight"]),
            ("arm64 sub-3x control error fails safe", "macos-26", 1.5, 1, "regression", ["stage4_highlight"]),
        )
        for name, runner, factor, expected_code, expected_verdict, expected_confirmed in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as tmp:
                tmp_dir = Path(tmp)
                baseline_path = tmp_dir / "baseline.json"
                baseline_path.write_text(
                    json.dumps(
                        {"rust_stages": {"stage4_highlight": _measured(runner, 10.0, 10.1, 9.9)}}
                    ),
                    encoding="utf-8",
                )
                candidate = {
                    "schema_version": 1,
                    "suite": "rust_core",
                    "runner": runner,
                    "commit": "cand0003",
                    "timestamp": "2026-12-24T00:00:00Z",
                    "metrics": {
                        "stage4_highlight": {
                            "mean_ms": 10.0 * factor, "median_ms": 10.0 * factor,
                            "min_ms": 9.8 * factor, "std_dev_ms": 0.1, "sample_count": 30,
                        }
                    },
                }
                cand_path = tmp_dir / "cand.json"
                repeat_path = tmp_dir / "repeat.json"
                control_dir = tmp_dir / "control"
                report_path = tmp_dir / "report.json"
                md_path = tmp_dir / "summary.md"
                cand_path.write_text(json.dumps(candidate), encoding="utf-8")

                repeat_script = tmp_dir / "repeat.py"
                repeat_script.write_text(
                    f"import shutil; shutil.copyfile({str(cand_path)!r}, {str(repeat_path)!r})\n",
                    encoding="utf-8",
                )
                failing_control = tmp_dir / "failing_control.py"
                failing_control.write_text(
                    "import sys\n"
                    "print('error: the benchmark itself changed, so the two cannot be compared', file=sys.stderr)\n"
                    "sys.exit(1)\n",
                    encoding="utf-8",
                )
                code = trend_store.main(
                    [
                        "compare",
                        "--candidate", str(cand_path),
                        "--baseline", str(baseline_path),
                        "--json-out", str(report_path),
                        "--markdown-out", str(md_path),
                        "--repeat-candidate", str(repeat_path),
                        "--repeat-command", f"{sys.executable} {repeat_script}",
                        "--control-dir", str(control_dir),
                        "--control-command", f"{sys.executable} {failing_control}",
                        "--fail-on-regression",
                    ]
                )
                report = json.loads(report_path.read_text(encoding="utf-8"))
                markdown = md_path.read_text(encoding="utf-8")
                self.assertEqual(code, expected_code)
                self.assertEqual(report["repeat"]["verdict"], expected_verdict)
                self.assertEqual(report["repeat"]["confirmed"], expected_confirmed)
                self.assertIsNotNone(report["repeat"]["control"]["error"])
                if expected_verdict == "unconfirmed":
                    self.assertIn("SLOWER, UNCONFIRMED", markdown)
                    self.assertIn("sub-3x slowdowns", markdown)
                else:
                    self.assertIn("the regression stands", markdown)

    def test_tripled_intel_benchmark_still_fails(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        manifest = trend_store.read_json(repo_root / "contracts" / "perf" / "baseline.json")
        for factor, expected in ((2.9, "unconfirmed"), (3.1, "regression")):
            with self.subTest(factor=factor):
                slower = (factor - 1) * 100
                report = self._compare_on(
                    "macos-26-intel", manifest, (0.000317, 0.0), (0.3254 * factor, slower),
                    gross_only=True,
                )
                self.assertEqual(_status(report, "stage4_highlight"), expected)
                self.assertEqual(report["has_regression"], expected == "regression")

    def test_slow_drift_does_not_fail_intel_without_control(self) -> None:
        for runner, gross_only, expected in (
            ("macos-26", None, "regression"),
            ("macos-26-intel", True, "unconfirmed"),
            ("macos-26-intel", False, "regression"),
        ):
            runs = {"stage4_highlight": _measured(runner, 1.0, 1.06, 1.06, 1.07)}
            with self.subTest(runner=runner, gross_only=gross_only):
                report = self._compare_on(
                    runner, {"rust_stages": runs}, None, (1.15, 15.0), gross_only=gross_only
                )
                self.assertEqual(_status(report, "stage4_highlight"), expected)

    def _compare_on(
        self, runner: str, manifest: dict, stage2, stage4, gross_only: bool | None = None
    ) -> dict:
        """Compare (median, percent change of the fastest sample) for each stage."""
        snapshot = _make_rust_snapshot("c", "2026-12-24T00:00:00Z", 4.0, runner=runner)
        snapshot["metrics"] = {}
        for name, figures in (("stage2_incremental", stage2), ("stage4_highlight", stage4)):
            if figures is None:
                continue
            median, fastest_pct = figures
            runs = manifest["rust_stages"][name]["baseline"]["runs"][runner]
            fastest = statistics.median(run.get("min_ms") or run["mean_ms"] for run in runs)
            snapshot["metrics"][name] = {
                "mean_ms": median, "median_ms": median,
                "min_ms": fastest * (1 + fastest_pct / 100),
                "std_dev_ms": median * 0.01, "sample_count": 30,
            }
        contract = {
            name: entry
            for name, entry in manifest["rust_stages"].items()
            if name in snapshot["metrics"]
        }
        return trend_store.compare_snapshot(
            snapshot, [], {"rust_stages": contract}, gross_only=gross_only
        )

    def test_baseline_manifest_covers_all_swift_bench_scenarios_and_rich_fixture(self) -> None:
        import re

        repo_root = Path(__file__).resolve().parents[2]
        baseline = json.loads(
            (repo_root / "contracts" / "perf" / "baseline.json").read_text(encoding="utf-8")
        )
        excluded = [x.lower() for x in baseline["fixture"].get("excluded_constructs", [])]
        self.assertNotIn("tables", excluded)
        self.assertNotIn("nested lists", excluded)

        bench_swift = (
            repo_root / "app" / "MarkDevBench" / "MarkDevBench.swift"
        ).read_text(encoding="utf-8")
        scenarios = set(re.findall(r'results\["([a-z0-9_]+)"\]', bench_swift))
        self.assertTrue(scenarios, "no results[...] scenarios found in MarkDevBench.swift")
        # Equal sets, not a count: a count goes stale with every new scenario, and
        # an entry with no benchmark behind it would be reported missing forever.
        self.assertEqual(scenarios, set(baseline["swift_release_scenarios"]))


if __name__ == "__main__":
    unittest.main()
