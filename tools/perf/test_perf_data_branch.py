"""Exercises tools/perf/perf_data_branch.sh against throwaway repositories."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = Path(__file__).resolve().parent / "perf_data_branch.sh"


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
            for name in ("ci.yml", "corpus.yml")
        }

    def test_history_is_only_reached_through_the_shared_script(self) -> None:
        for name, source in self.workflows.items():
            with self.subTest(name):
                self.assertNotRegex(source, r"git\b.*\bperf-data\b|2>/dev/null; then")
                self.assertIn("perf_data_branch.sh", source)

    def test_publishing_does_not_wait_for_a_passing_comparison(self) -> None:
        job = re.search(r"(?ms)^  publish-perf-data:\n(.*?)(?=^  \S)", self.workflows["ci.yml"])
        assert job is not None
        self.assertIn("needs: [rust-checks, macos-app]", job[1])
        self.assertRegex(job[1], r"(?m)^    if: \$\{\{ !cancelled\(\) && github\.event_name == 'push'")

    def compare_step(self, suite: str) -> str:
        """The shell of a compare step, with matrix expressions filled in."""
        blocks = re.findall(r"(?ms)^        run: \|\n(.*?)(?=^      - |^  \S|\Z)", self.workflows["ci.yml"])
        step = next(b for b in blocks if "trend_store.py compare" in b and f"/{suite}-" in b)
        return re.sub(r"(?m)^ {10}", "", step).replace("${{ matrix.runner }}", "macos-26")

    def test_compare_steps_turn_each_exit_code_into_the_right_outcome(self) -> None:
        # exit code of the comparison -> exit code of the step
        outcomes = {0: 0, 1: 1, 2: 2, 3: 3, 4: 0}
        for suite in ("rust", "swift"):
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
                    self.assertEqual("::warning::" in result.stdout, code == 4)


if __name__ == "__main__":
    unittest.main()
