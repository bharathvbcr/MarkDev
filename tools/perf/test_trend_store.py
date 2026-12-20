"""Unit tests for tools/perf/trend_store.py."""

from __future__ import annotations

import json
from pathlib import Path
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



class CiWorkflowTests(unittest.TestCase):
    """The PR comparison is a report, never a gate.

    One snapshot of history and a +10% mean threshold are well inside a shared
    CI runner's run-to-run noise, so a comparison allowed to fail the job would
    fail pull requests for nothing they changed.
    """

    def test_pull_request_comparisons_do_not_fail_on_regression(self) -> None:
        workflow = (
            Path(__file__).resolve().parents[2] / ".github" / "workflows" / "ci.yml"
        ).read_text(encoding="utf-8")
        compare_steps = workflow.count("trend_store.py compare")
        self.assertEqual(compare_steps, 2, "expected the Rust and Swift compare steps")
        self.assertNotIn("--fail-on-regression", workflow)


if __name__ == "__main__":
    unittest.main()
