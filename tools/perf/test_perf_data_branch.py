"""Exercises tools/perf/perf_data_branch.sh against throwaway repositories."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = Path(__file__).resolve().parent / "perf_data_branch.sh"
sys.path.insert(0, str(Path(__file__).resolve().parent))
import trend_store

COMMIT = "c0ffee" * 6 + "c0ff"
# The part of project.yml that a comparison of two Swift benchmarks depends on.
PROJECT = """\
name: MarkDev
settings:
  base:
    MARKETING_VERSION: "{version}"
targets:
  MarkDev:
    type: application
  # A comment between targets.
  MarkDevBench:
    type: tool
    settings:
      SWIFT_OPTIMIZATION_LEVEL: "{bench_setting}"
schemes:
  MarkDevBench:
    build:
      targets:
        MarkDevBench: all
"""
# Stands in for the recipes that build the previous commit: it logs the call and
# leaves a benchmark of the previous sources where Xcode would.
FAKE_BUILD = """\
import os, pathlib, sys
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write("just " + " ".join(sys.argv[1:]) + "\\n")
if os.environ.get("FAKE_BUILD_FAILS"):
    sys.exit(65)
source = pathlib.Path(sys.argv[sys.argv.index("--working-directory") + 1])
if (source / "app/code.swift").read_text() != "one":
    sys.exit("the previous build did not get the previous sources")
bench = source / "build/DerivedData/Release/Build/Products/Release/MarkDevBench"
bench.parent.mkdir(parents=True)
run = f'FAKE_IS_PREVIOUS=1 exec "{sys.executable}" "{os.environ["FAKE_BENCH"]}" "$@"'
bench.write_text(f"#!/bin/sh\\n{run}\\n")
bench.chmod(0o755)
"""
# Plays both benchmarks. $FAKE_MS is how long everything took; $FAKE_STOP makes
# it stop after one Rust stage, or before the Swift report, with that exit code.
# $FAKE_PREVIOUS_MS is how long the previous commit takes, from its own directory.
FAKE_BENCHMARK = """\
import json, os, pathlib, sys
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(" ".join([pathlib.Path(sys.argv[0]).name, *sys.argv[1:]]) + "\\n")
if "--no-run" in sys.argv:
    sys.exit(0)
ms, stop = float(os.environ["FAKE_MS"]), os.environ.get("FAKE_STOP")
if "control-source" in os.getcwd() or os.environ.get("FAKE_IS_PREVIOUS"):
    ms = float(os.environ["FAKE_PREVIOUS_MS"])
if "--output" in sys.argv:
    if stop is None:
        times = dict.fromkeys(["min_ms", "median_ms", "mean_ms", "p95_ms", "max_ms"], ms)
        report = {"scenarios": {"keystroke": {"samples_ms": [ms] * 5, **times}}}
        pathlib.Path(sys.argv[sys.argv.index("--output") + 1]).write_text(json.dumps(report))
else:
    for stage in json.loads(os.environ["FAKE_STAGES"]):
        new = pathlib.Path(os.environ["CRITERION_HOME"], *stage, "new")
        new.mkdir(parents=True)
        point = {"point_estimate": ms * 1e6}
        (new / "estimates.json").write_text(json.dumps({"mean": point, "median": point, "std_dev": point}))
        (new / "sample.json").write_text(json.dumps({"iters": [1, 1], "times": [ms * 1e6] * 2}))
        if stop is not None:
            break
sys.exit(int(stop or 0))
"""


class PerfDataBranchTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.env = {
            **{k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "GITHUB_"))},
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_SYSTEM": os.devnull,
            "GIT_TERMINAL_PROMPT": "0",
            "TMPDIR": str(self.tmp),
        }
        self.origin = self.tmp / "origin.git"
        self.work = self.tmp / "work"
        self.git("init", "--bare", "-b", "main", self.origin, cwd=self.tmp)
        self.git("init", "-b", "main", self.work, cwd=self.tmp)
        self.git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--allow-empty", "-m", "x")
        self.git("remote", "add", "origin", self.origin)
        self.git("push", "origin", "main")

    def git(self, *args: object, cwd: Path | None = None) -> str:
        return subprocess.run(
            ["git", *map(str, args)], cwd=cwd or self.work, env=self.env,
            check=True, capture_output=True, text=True, timeout=60,
        ).stdout

    def script(self, *args: object) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(SCRIPT), *map(str, args)], cwd=self.work, env=self.env,
            capture_output=True, text=True, timeout=60,
        )

    def snapshot(self, day: int, ms: float) -> Path:
        path = self.tmp / f"snap-{day}.json"
        metric = {"mean_ms": ms, "median_ms": ms, "min_ms": ms, "std_dev_ms": 0.01, "sample_count": 5}
        path.write_text(
            json.dumps(
                {
                    "schema_version": 1, "suite": "corpus", "runner": "ubuntu-latest",
                    "commit": f"commit{day}", "timestamp": f"2026-12-{day:02d}T00:00:00Z",
                    "metrics": {"m": metric},
                }
            ),
            encoding="utf-8",
        )
        return path

    def published(self) -> list[dict]:
        index = json.loads(self.git("--git-dir", self.origin, "show", "perf-data:index.json"))
        return index["entries"]

    def test_absent_branch_is_reported_plainly(self) -> None:
        result = self.script("fetch", "out")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no perf-data branch yet", result.stdout)
        self.assertFalse((self.work / "out").exists())

    def test_unreachable_origin_fails_and_never_reads_as_absent(self) -> None:
        self.git("remote", "set-url", "origin", self.tmp / "nowhere.git")
        for args in (("fetch", "out"), ("publish", "m", self.snapshot(1, 5.0))):
            with self.subTest(args[0]):
                result = self.script(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("::error::", result.stdout)
                self.assertNotIn("no perf-data branch yet", result.stdout)

    def test_branch_that_cannot_be_fetched_fails(self) -> None:
        self.assertEqual(self.script("publish", "m", self.snapshot(1, 5.0)).returncode, 0)
        # origin still advertises the branch, but its objects are gone.
        shutil.rmtree(self.origin / "objects")
        (self.origin / "objects").mkdir()
        self.git("update-ref", "-d", "refs/remotes/origin/perf-data")
        self.git("gc", "--prune=now")
        result = self.script("fetch", "out")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("::error::", result.stdout)

    def test_publish_starts_the_branch_then_appends_and_marks_regressions(self) -> None:
        first = self.script("publish", "first", self.snapshot(1, 5.0))
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.git("branch", "-D", "perf-data")  # each CI job starts from a fresh clone
        second = self.script("publish", "second", self.snapshot(2, 50.0))
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual([e["status"] for e in self.published()], ["no_baseline", "regression"])

        self.assertEqual(self.script("fetch", "out").returncode, 0)
        self.assertEqual(len(list((self.work / "out/snapshots/ubuntu-latest").glob("*.json"))), 2)

    def test_publish_records_what_exists_and_names_what_does_not(self) -> None:
        result = self.script("publish", "m", self.tmp / "absent.json", self.snapshot(1, 5.0))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::warning::no snapshot to record at", result.stdout)
        self.assertEqual(len(self.published()), 1)

    def test_publish_with_nothing_to_record_fails(self) -> None:
        result = self.script("publish", "m", self.tmp / "absent.json")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("::error::no benchmark produced a snapshot", result.stdout)

    def test_bad_arguments_fail(self) -> None:
        for args in ((), ("fetch",), ("publish", "m"), ("other", "x", "y")):
            with self.subTest(args):
                self.assertEqual(self.script(*args).returncode, 2)


class WorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflows = {
            name: (REPO / ".github/workflows" / name).read_text(encoding="utf-8")
            for name in ("ci.yml", "main.yml", "corpus.yml")
        }

    def test_history_is_only_reached_through_the_shared_script(self) -> None:
        for name, source in self.workflows.items():
            with self.subTest(name):
                self.assertNotRegex(source, r"git\b.*\bperf-data\b|2>/dev/null; then")
                self.assertIn("perf_data_branch.sh", source)

    def test_publishing_does_not_wait_for_a_passing_comparison(self) -> None:
        job = re.search(r"(?ms)^  publish-perf-data:\n(.*?)(?=^  \S|\Z)", self.workflows["main.yml"])
        assert job is not None
        self.assertIn("needs: checks", job[1])
        self.assertRegex(job[1], r"(?m)^    if: \$\{\{ !cancelled\(\) && github\.event_name == 'push'")

    def compare_step(self, suite: str) -> str:
        """The shell of a compare step, with matrix expressions filled in."""
        blocks = re.findall(r"(?ms)^        run: \|\n(.*?)(?=^      - |^  \S|\Z)", self.workflows["ci.yml"])
        step = next(b for b in blocks if "trend_store.py compare" in b and f"/{suite}-" in b)
        script = re.sub(r"(?m)^ {10}", "", step).replace("${{ matrix.runner }}", "macos-26")
        return script.replace("${{ github.sha }}", COMMIT)

    def test_compare_steps_turn_each_exit_code_into_the_right_outcome(self) -> None:
        # exit code of the comparison -> (exit code of the step, warns_on_4)
        suite_outcomes = {
            "rust": ({0: 0, 1: 1, 2: 2, 3: 3, 4: 4}, False),
            "swift": ({0: 0, 1: 1, 2: 2, 3: 3, 4: 4}, False),
            "corpus": ({0: 0, 1: 1, 2: 2, 3: 3, 4: 0}, True),
        }
        for suite, (outcomes, warns_on_4) in suite_outcomes.items():
            script = self.compare_step(suite)
            for code, expected in outcomes.items():
                with self.subTest(suite=suite, code=code), tempfile.TemporaryDirectory() as tmp:
                    bin_dir = Path(tmp) / "bin"
                    bin_dir.mkdir()
                    (bin_dir / "python3").write_text(f"#!/bin/sh\nexit {code}\n")
                    (bin_dir / "bash").write_text("#!/bin/sh\nexit 0\n")
                    for tool in bin_dir.iterdir():
                        tool.chmod(0o755)
                    result = subprocess.run(
                        ["/bin/bash", "-e", "-c", script], cwd=tmp, capture_output=True, text=True,
                        env={"PATH": f"{bin_dir}:/usr/bin:/bin", "GITHUB_STEP_SUMMARY": f"{tmp}/summary"},
                        timeout=60,
                    )
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertEqual("::warning::" in result.stdout, code == 4 and warns_on_4)
                    self.assertEqual("::error::" in result.stdout, code == 4 and not warns_on_4)

    def run_compare_step(
        self, suite: str, first_ms: float, repeat_ms: float, stop: int | None = None,
        previous_ms: float | None = None, benchmark_changed: bool = False,
        bench_settings_changed: bool = False, build_fails: bool = False,
    ):
        """Run a compare step for real; only the benchmark programs are fake.

        Every metric is pinned at 10 ms and took `first_ms` in the first run. With
        `previous_ms` there is a repository, whose previous commit takes that long.
        """
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        tmp = Path(directory.name)
        stages = list(trend_store.RUST_STAGE_BENCH_MAP.items())
        section, runner, name, metrics = {
            "rust": ("rust_stages", "macos-26", "rust-macos-26", [stage for stage, _ in stages]),
            "swift": ("swift_release_scenarios", "xcode-27", "swift-xcode-27", ["keystroke"]),
        }[suite]
        (tmp / "tools").symlink_to(REPO / "tools")
        shutil.copy(REPO / "justfile", tmp)
        (tmp / "contracts/perf").mkdir(parents=True)
        (tmp / "contracts/conformance").symlink_to(REPO / "contracts/conformance")
        pinned = [
            {"run_id": i, "commit": "a" * 40, "measured_at": f"2026-12-0{i}T00:00:00Z", "median_ms": 10.0}
            for i in (1, 2, 3)
        ]
        baseline = {"status": "measured", "runs": {runner: pinned}}
        (tmp / "contracts/perf/baseline.json").write_text(
            json.dumps({section: {metric: {"baseline": baseline} for metric in metrics}})
        )
        (tmp / "core").mkdir()
        commit = COMMIT
        if previous_ms is not None:
            commit = self.commit_twice(tmp, benchmark_changed, bench_settings_changed)
        (tmp / "build/perf/spec-results").mkdir(parents=True)
        (tmp / "build/perf/spec-results/gfm-0.29.json").write_text('{"total": 672, "pass": 672}')
        metric = {"mean_ms": first_ms, "median_ms": first_ms, "min_ms": first_ms, "std_dev_ms": 0.1}
        first = {
            "schema_version": 1, "suite": "rust_core" if suite == "rust" else "swift_release",
            "runner": runner, "commit": commit, "timestamp": "2026-12-21T00:00:00Z",
            "metrics": dict.fromkeys(metrics, metric),
        }
        (tmp / f"build/perf/{name}.json").write_text(json.dumps(first))

        fake = tmp / "fake_benchmark.py"
        fake.write_text(FAKE_BENCHMARK)
        build = tmp / "fake_build.py"
        build.write_text(FAKE_BUILD)
        products = tmp / "build/DerivedData/Release/Build/Products/Release"
        for path, body in {
            tmp / "bin/bash": "exit 0",  # perf_data_branch.sh fetch: no history yet
            tmp / "bin/python3": f'exec "{sys.executable}" "$@"',
            # `--justfile` is how the control builds the previous commit.
            tmp / "bin/just": (
                f'[ "$1" = --justfile ] && exec "{sys.executable}" "{build}" "$@"\n'
                f'exec "{shutil.which("just")}" "$@"'
            ),
            tmp / "bin/cargo": f'exec "{sys.executable}" "{fake}" "$@"',
            products / "MarkDevBench": f'exec "{sys.executable}" "{fake}" "$@"',
        }.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"#!/bin/sh\n{body}\n")
            path.chmod(0o755)
        env = {
            "PATH": f"{tmp}/bin:/usr/bin:/bin", "GITHUB_STEP_SUMMARY": f"{tmp}/summary",
            "HOME": str(tmp), "FAKE_LOG": f"{tmp}/log", "FAKE_MS": str(repeat_ms),
            "FAKE_STAGES": json.dumps([bench for _, bench in stages]),
        }
        if stop is not None:
            env["FAKE_STOP"] = str(stop)
        if previous_ms is not None:
            env["FAKE_PREVIOUS_MS"] = str(previous_ms)
        env["FAKE_BENCH"] = str(fake)
        if build_fails:
            env["FAKE_BUILD_FAILS"] = "1"
        result = subprocess.run(
            ["/bin/bash", "-e", "-c", self.compare_step(suite).replace(COMMIT, commit)],
            cwd=tmp, env=env, capture_output=True, text=True, timeout=120,
        )
        log = tmp / "log"
        runs = log.read_text().splitlines() if log.is_file() else []
        self.assertEqual(json.loads((tmp / f"build/perf/{name}.json").read_text()), first)
        return result, runs, (tmp / "summary").read_text(), tmp / f"build/perf/{name}"

    def commit_twice(
        self, repository: Path, benchmark_changed: bool, bench_settings_changed: bool = False
    ) -> str:
        """Make two commits that differ in code, or in a benchmark; return the second.

        Each commit also moves the app's version, which no comparison may mind.
        """

        def git(*args: str) -> str:
            env = {"PATH": "/usr/bin:/bin", "HOME": str(repository), "GIT_CONFIG_NOSYSTEM": "1"}
            identity = ("-c", "user.name=t", "-c", "user.email=t@example.com")
            return subprocess.run(
                ["git", *identity, *args], cwd=repository, env=env,
                check=True, capture_output=True, text=True, timeout=60,
            ).stdout.strip()

        git("init", "-b", "main")
        (repository / "core/benches").mkdir()
        (repository / "app/MarkDevBench").mkdir(parents=True)
        for version in ("one", "two"):
            (repository / "core/code.rs").write_text(version)
            (repository / "app/code.swift").write_text(version)
            changed = version if benchmark_changed else ""
            (repository / "core/benches/stages.rs").write_text(changed)
            (repository / "app/MarkDevBench/MarkDevBench.swift").write_text(changed)
            bench_setting = version if bench_settings_changed else ""
            (repository / "project.yml").write_text(
                PROJECT.format(version=version, bench_setting=bench_setting)
            )
            git("add", "core", "app", "project.yml")
            git("commit", "-m", version)
        return git("rev-parse", "HEAD")

    def test_rust_step_tells_a_slow_machine_from_slower_code(self) -> None:
        for name, previous, expected, outcome in (
            ("the previous commit is as slow", 15.0, 0, "SLOW MACHINE"),
            ("only this commit is slow", 10.0, 1, "REGRESSION CONFIRMED"),
        ):
            with self.subTest(name):
                result, runs, summary, prefix = self.run_compare_step(
                    "rust", 15.0, 15.0, previous_ms=previous
                )
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                # The repeat, the build of the previous commit, and three runs of each.
                self.assertEqual(len(runs), 1 + 1 + 6)
                self.assertIn(outcome, summary)
                self.assertEqual("::warning::" in result.stdout, expected == 0)
                control = json.loads(Path(f"{prefix}-compare.json").read_text())["repeat"]["control"]
                self.assertIsNone(control["error"])
                self.assertTrue(control["comparisons"])
                for row in control["comparisons"]:
                    self.assertEqual((row["current_ms"], row["previous_ms"]), (15.0, previous))

    def test_a_changed_benchmark_cannot_excuse_a_regression(self) -> None:
        result, runs, summary, _ = self.run_compare_step(
            "rust", 15.0, 15.0, previous_ms=15.0, benchmark_changed=True
        )
        self.assertEqual((result.returncode, len(runs)), (1, 1), result.stdout + result.stderr)
        self.assertIn("the benchmark itself changed", result.stderr)
        self.assertIn("the regression stands", summary)

    def test_swift_step_tells_a_slow_machine_from_slower_code(self) -> None:
        for name, previous, expected, outcome in (
            ("the previous commit is as slow", 15.0, 0, "SLOW MACHINE"),
            ("only this commit is slow", 10.0, 1, "REGRESSION CONFIRMED"),
        ):
            with self.subTest(name):
                result, runs, summary, prefix = self.run_compare_step(
                    "swift", 15.0, 15.0, previous_ms=previous
                )
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                self.assertIn(outcome, summary)
                self.assertEqual("::warning::" in result.stdout, expected == 0)
                # The repeat, one build of the previous commit by the recipes that
                # build this one, then the two commits in alternation.
                repeat, build, *rounds = runs
                self.assertRegex(
                    build,
                    r"^just --justfile \S+/justfile --working-directory \S+/app-control-source "
                    r"build-core generate build-app-bench$",
                )
                outputs = [line.split("--output ")[1] for line in rounds]
                self.assertEqual(
                    outputs,
                    [
                        f"build/perf/app-control/raw-{side}-{i}.json"
                        for i in (1, 2, 3) for side in ("previous", "current")
                    ],
                )
                control = prefix.parent / "app-control"
                records = {
                    path.stem: json.loads(path.read_text()) for path in control.glob("[cp]*.json")
                }
                self.assertEqual(len(records), 6)
                head = records["current-1"]["commit"]
                parent = records["previous-1"]["commit"]
                self.assertEqual({records[f"current-{i}"]["commit"] for i in (1, 2, 3)}, {head})
                self.assertEqual({records[f"previous-{i}"]["commit"] for i in (1, 2, 3)}, {parent})
                self.assertNotEqual(head, parent)
                settled = json.loads(Path(f"{prefix}-compare.json").read_text())["repeat"]["control"]
                self.assertEqual(settled["previous_commit"], parent)
                for row in settled["comparisons"]:
                    self.assertEqual((row["current_ms"], row["previous_ms"]), (15.0, previous))

    def test_a_swift_comparison_that_cannot_be_trusted_leaves_the_regression(self) -> None:
        # Refused before anything is built, or failed while building.
        for name, changes, builds, why in (
            ("benchmark sources", {"benchmark_changed": True}, 0, "the benchmark itself changed"),
            ("benchmark target", {"bench_settings_changed": True}, 0, "MarkDevBench in project.yml changed"),
            ("previous does not build", {"build_fails": True}, 1, "exit status"),
        ):
            with self.subTest(name):
                result, runs, summary, _ = self.run_compare_step(
                    "swift", 15.0, 15.0, previous_ms=15.0, **changes
                )
                self.assertEqual((result.returncode, len(runs)), (1, 1 + builds), result.stderr)
                self.assertIn(why, result.stderr + summary)
                self.assertIn("the regression stands", summary)

    def test_the_swift_control_refuses_before_it_builds_anything(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        tmp = Path(directory.name)
        shutil.copy(REPO / "justfile", tmp)
        (tmp / "core").mkdir()
        head = self.commit_twice(tmp, benchmark_changed=False)
        product = tmp / "build/DerivedData/Release/Build/Products/Release/MarkDevBench"

        def control(commit: str, why: str) -> None:
            result = subprocess.run(
                [shutil.which("just"), "bench-app-control", "xcode-27", commit, "build/perf/app-control"],
                cwd=tmp, capture_output=True, text=True, timeout=60,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(why, result.stderr)
            self.assertFalse((tmp / "build/perf/app-control-source").exists())

        def commit_all(message: str) -> str:
            for args in (("add", "project.yml", "app"), ("commit", "-m", message)):
                subprocess.run(
                    ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                    cwd=tmp, check=True, capture_output=True, timeout=60,
                )
            return subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=tmp, check=True, capture_output=True,
                text=True, timeout=60,
            ).stdout.strip()

        with self.subTest("no benchmark from this commit"):
            control(head, "MarkDevBench is missing")
        product.parent.mkdir(parents=True)
        product.write_text("#!/bin/sh\n")
        product.chmod(0o755)
        with self.subTest("another commit is checked out"):
            control("HEAD^", "recipe")
        with self.subTest("no MarkDevBench entries to compare"):
            (tmp / "project.yml").write_text("name: MarkDev\n")
            commit_all("one")
            (tmp / "app/code.swift").write_text("three")
            control(commit_all("two"), "or was not found")
        with self.subTest("no parent"):
            shutil.rmtree(tmp / ".git")
            subprocess.run(["git", "init", "-b", "main"], cwd=tmp, check=True, capture_output=True, timeout=60)
            control(commit_all("only"), "recipe")

    def test_the_previous_commit_is_checked_out_for_every_comparing_job(self) -> None:
        jobs = dict(
            re.findall(r"(?ms)^  ([a-z0-9-]+):\n(.*?)(?=^  [a-z0-9-]+:\n|\Z)", self.workflows["ci.yml"])
        )
        comparing = {name for name, body in jobs.items() if "--control-command" in body}
        self.assertEqual(comparing, {"rust-checks", "macos-app"})
        for name in comparing:
            with self.subTest(name):
                self.assertIn("          fetch-depth: 2\n", jobs[name])

    def test_the_swift_control_fits_inside_its_job(self) -> None:
        job = self.workflows["ci.yml"].split("\n  macos-app:\n")[1].split("\n  macos-15-compat:")[0]
        control = float(re.search(r"--control-timeout (\d+)", job)[1])
        limit = int(re.search(r"(?m)^    timeout-minutes: (\d+)$", job)[1])
        # Jobs without a comparison have taken 30 to 35 minutes.
        self.assertLessEqual(35 + control / 60, limit)
        self.assertIn("            build/perf/app-control\n", job)

    def test_compare_steps_repeat_the_benchmark_only_for_a_regression(self) -> None:
        commands = {
            "rust": ["fake_benchmark.py bench --locked --bench pipeline_stages"],
            "swift": ["fake_benchmark.py --output build/perf/swift-bench-repeat.json"],
        }
        for suite, command in commands.items():
            for name, first, repeat, expected in (
                ("clean", 10.0, 99.0, 0),
                ("not confirmed", 15.0, 10.0, 0),
                ("confirmed", 15.0, 15.0, 1),
            ):
                with self.subTest(suite=suite, case=name):
                    result, runs, summary, prefix = self.run_compare_step(suite, first, repeat)
                    self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                    self.assertEqual(runs, [] if name == "clean" else command)
                    # No repository here, so the Rust step cannot measure the previous
                    # commit. It says so, and the regression stands.
                    no_control = name == "confirmed"
                    self.assertEqual("::warning::" in result.stdout, name == "not confirmed" or no_control)
                    self.assertEqual("the regression stands" in summary, no_control)
                    self.assertEqual("REGRESSION" in summary, name != "clean")
                    if name != "clean":
                        self.assertIn("+50.00%", summary)
                        report = json.loads(Path(f"{prefix}-compare.json").read_text())
                        self.assertEqual(report["verdict"], "regression")
                        repeated = json.loads(Path(f"{prefix}-repeat.json").read_text())
                        medians = {m["median_ms"] for m in repeated["metrics"].values()}
                        self.assertEqual(medians, {repeat})
                        if suite == "rust":
                            self.assertEqual(repeated["conformance"]["gfm_0_29"]["pass"], 672)

    def test_compare_steps_fail_when_the_repeat_stops_early(self) -> None:
        # Exit 0 as well: a benchmark that quietly measured less is no better.
        for suite in ("rust", "swift"):
            for stop in (0, 1, 101):
                with self.subTest(suite=suite, stop=stop):
                    result, runs, summary, _ = self.run_compare_step(suite, 15.0, 10.0, stop=stop)
                    self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                    self.assertEqual(len(runs), 1)
                    self.assertIn("REPEAT COULD NOT RUN", summary)

    def test_the_corpus_step_leaves_the_benchmark_build_alone(self) -> None:
        # Both build the same crates. Cargo rebuilds them when this value changes,
        # which costs an Intel runner two to five minutes before it can repeat.
        exported = re.search(
            r'(?m)^export MACOSX_DEPLOYMENT_TARGET := ("[\d.]+")$', (REPO / "justfile").read_text()
        )
        assert exported is not None
        step = re.search(
            r"(?ms)^      - name: Run Mermaid & Markdown corpus check.*?(?=^      - )",
            self.workflows["ci.yml"],
        )
        assert step is not None
        self.assertIn(f"          MACOSX_DEPLOYMENT_TARGET: {exported[1]}\n", step[0])

    def test_every_published_snapshot_is_where_its_artifact_puts_it(self) -> None:
        # upload-artifact drops the folder that all of an artifact's paths share, so
        # what one job uploads elsewhere decides where another job finds this file.
        uploaded = set()
        uploads = re.findall(
            r"uses: actions/upload-artifact@.*\n        with:\n          name: (perf-\S.*)\n"
            r"          path: \|\n((?: {12}\S.*\n)+)",
            self.workflows["ci.yml"],
        )
        for name, block in uploads:
            for runner in ("macos-26", "macos-26-intel"):
                artifact, *paths = (
                    line.strip().replace("${{ matrix.runner }}", runner)
                    for line in (name, *block.splitlines())
                )
                shared = os.path.commonpath(paths)
                uploaded |= {f"{artifact}/{os.path.relpath(path, shared)}" for path in paths}

        published = re.findall(r"build/downloaded-perf/(\S+\.json)", self.workflows["main.yml"])
        self.assertEqual(len(published), 5)
        self.assertEqual([path for path in published if path not in uploaded], [])

    def test_the_repeat_is_uploaded_but_never_published(self) -> None:
        source = self.workflows["ci.yml"]
        uploads = re.findall(r"(?ms)^          name: (perf-[^\n]+)\n          path: \|\n(.*?)(?=^      - |^  \S)", source)
        self.assertEqual([name for name, _ in uploads], ["perf-rust-${{ matrix.runner }}", "perf-swift-xcode-27"])
        for name, paths in uploads:
            with self.subTest(name):
                self.assertRegex(paths, r"(?m)^            build/perf/\S.*-repeat\.json$")
        self.assertIn("build/perf/criterion-repeat", uploads[0][1])
        self.assertIn("build/perf/swift-bench-repeat.json", uploads[1][1])
        # Whichever workflow holds the publishing job.
        jobs = [
            job
            for path in (REPO / ".github/workflows").glob("*.yml")
            for job in re.findall(r"(?ms)^  publish-perf-data:\n(.*?)(?=^  \S|\Z)", path.read_text())
        ]
        self.assertEqual(len(jobs), 1)
        self.assertNotIn("repeat", jobs[0])


if __name__ == "__main__":
    unittest.main()
