"""Unit tests for the semantic color palette manifest validator and generator."""

from __future__ import annotations

import copy
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import generate_palette as gp  # noqa: E402


class SemanticPaletteGeneratorTests(unittest.TestCase):
    def setUp(self) -> None:
        self.manifest = json.loads(gp.DEFAULT_MANIFEST.read_text(encoding="utf-8"))

    def test_shipped_manifest_passes_all_wcag_assertions(self) -> None:
        errors = gp.validate_manifest(self.manifest)
        self.assertEqual(errors, [])

    def test_contrast_ratio_black_on_white_is_21(self) -> None:
        black = gp.parse_hex_color("#000000")
        white = gp.parse_hex_color("#FFFFFF")
        self.assertAlmostEqual(gp.contrast_ratio(black, white), 21.0, places=2)

    def test_alpha_compositing_detects_low_contrast_border(self) -> None:
        broken = copy.deepcopy(self.manifest)
        # 11% black on white yields ~1.25:1, well below SC 1.4.11 (3:1).
        broken["appearances"]["light"]["codeBorder"] = "#0000001C"
        errors = gp.validate_manifest(broken)
        self.assertTrue(
            any("border-code-on-page" in err and "[light]" in err for err in errors),
            f"Expected light codeBorder failure, got: {errors}",
        )

    def test_text_contrast_below_4_5_is_rejected(self) -> None:
        broken = copy.deepcopy(self.manifest)
        # Light yellow on light code surface fails SC 1.4.3 (4.5:1).
        broken["appearances"]["light"]["syntaxAttribute"] = "#FFD60A"
        errors = gp.validate_manifest(broken)
        self.assertTrue(
            any("syntax-attribute-on-code" in err and "[light]" in err for err in errors),
            f"Expected syntaxAttribute failure, got: {errors}",
        )

    def test_highlight_fill_too_bright_for_the_inks_on_it_is_rejected(self) -> None:
        # The original dark fills: body text read on them, the other inks did not.
        broken = copy.deepcopy(self.manifest)
        broken["appearances"]["dark"]["highlightBackground"] = "#FACC1542"
        broken["appearances"]["highContrastDark"]["highlightBackground"] = "#FACC154D"
        # Every highlighted `inline-code-on-*` pair fails too; those have their own test.
        failed = {
            err.split(" (")[0] for err in gp.validate_manifest(broken) if "] prose-" in err
        }
        self.assertEqual(
            failed,
            {
                "[dark] prose-secondary-on-highlight",
                "[dark] prose-quote-on-highlight",
                "[dark] prose-marker-on-highlight",
                "[dark] prose-link-on-highlight",
                "[dark] prose-code-on-highlighted-code-surface",
                "[dark] prose-tag-on-highlighted-tag-surface",
                "[highContrastDark] prose-code-on-highlighted-code-surface",
            },
        )

    def test_highlight_outline_too_faint_for_its_fill_is_rejected_in_dark_only(self) -> None:
        broken = copy.deepcopy(self.manifest)
        for tokens in broken["appearances"].values():
            tokens["highlightBorder"] = "#FACC1526"
        failed = {err.split(" (")[0] for err in gp.validate_manifest(broken)}
        self.assertIn("[dark] border-highlight-on-page", failed)
        self.assertIn("[dark] border-highlight-on-callout-yellow", failed)
        self.assertIn("[highContrastDark] border-highlight-on-page", failed)
        self.assertEqual([f for f in failed if "ight] " in f], [])

    def test_assertion_scoped_to_no_known_appearance_is_rejected(self) -> None:
        for scope in ([], ["darkk"], ["dark", "sepia"], "dark", None):
            broken = copy.deepcopy(self.manifest)
            broken["contrast_assertions"][0]["appearances"] = scope
            errors = gp.validate_manifest(broken)
            self.assertTrue(any("invalid appearances" in err for err in errors), scope)

    def test_inline_code_pill_that_washes_out_its_surface_is_rejected(self) -> None:
        # The fenced panel's fill, which the pill used to share.
        broken = copy.deepcopy(self.manifest)
        dark = broken["appearances"]["dark"]
        dark["inlineCodeBackground"] = dark["codeBackground"]
        failed = {err.split(" (")[0] for err in gp.validate_manifest(broken)}
        for surface in ("table-header", "table-header-highlighted", "callout-blue", "callout-yellow"):
            self.assertIn(f"[dark] inline-code-on-{surface}", failed)
        self.assertNotIn("[dark] inline-code-on-page", failed)

    def test_inline_code_reads_on_appkits_dark_page_with_increase_contrast(self) -> None:
        # The contract's highContrastDark page is black, but AppKit's text
        # background stays #1E1E1E, where every translucent fill is lighter.
        system = copy.deepcopy(self.manifest)
        system["appearances"]["highContrastDark"]["page"] = "#1E1E1E"
        errors = [err for err in gp.validate_manifest(system) if "inline-code-on-" in err]
        self.assertEqual(errors, [])

    def test_high_contrast_dark_mermaid_failure_is_rejected(self) -> None:
        broken = copy.deepcopy(self.manifest)
        broken["appearances"]["highContrastDark"]["mermaidBorder"] = "#222226"
        errors = gp.validate_manifest(broken)
        self.assertTrue(
            any("mermaid-border-on-canvas" in err and "[highContrastDark]" in err for err in errors),
            f"Expected highContrastDark mermaidBorder failure, got: {errors}",
        )

    def test_low_contrast_vault_graph_non_text_token_is_rejected(self) -> None:
        broken = copy.deepcopy(self.manifest)
        # Light gray edge on light graphCanvas/page falls well below SC 1.4.11 (3:1).
        broken["appearances"]["light"]["graphEdgeDimmed"] = "#D4D4D8"
        errors = gp.validate_manifest(broken)
        self.assertTrue(
            any("graph-edge-dimmed-on-canvas" in err and "[light]" in err for err in errors),
            f"Expected light graphEdgeDimmed failure, got: {errors}",
        )

    def test_low_contrast_vault_graph_text_token_is_rejected(self) -> None:
        broken = copy.deepcopy(self.manifest)
        # Low-contrast warning ink on dark graphCanvas falls below SC 1.4.3 (4.5:1).
        broken["appearances"]["dark"]["graphWarning"] = "#8A5A20"
        errors = gp.validate_manifest(broken)
        self.assertTrue(
            any("graph-warning-on-canvas" in err and "[dark]" in err for err in errors),
            f"Expected dark graphWarning failure, got: {errors}",
        )

    def test_vault_graph_tokens_stay_in_swift_and_out_of_rust_mermaid_table(self) -> None:
        swift_output = gp.render_swift(self.manifest)
        rust_output = gp.render_rust(self.manifest)
        self.assertIn("public static let graphNode = Token(", swift_output)
        self.assertIn("public static let graphFocusRing = Token(", swift_output)
        self.assertNotIn("graphNode", rust_output)
        self.assertNotIn("graphFocusRing", rust_output)

    def test_check_mode_detects_generated_file_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            swift_out = tmp_path / "SemanticPalette.generated.swift"
            rust_out = tmp_path / "palette_generated.rs"
            self.assertEqual(
                gp.main(
                    [
                        "--manifest",
                        str(gp.DEFAULT_MANIFEST),
                        "--swift-out",
                        str(swift_out),
                        "--rust-out",
                        str(rust_out),
                        "--generate",
                    ]
                ),
                0,
            )
            self.assertEqual(
                gp.main(
                    [
                        "--manifest",
                        str(gp.DEFAULT_MANIFEST),
                        "--swift-out",
                        str(swift_out),
                        "--rust-out",
                        str(rust_out),
                        "--check",
                    ]
                ),
                0,
            )
            rust_out.write_text("// tampered\n", encoding="utf-8")
            self.assertEqual(
                gp.main(
                    [
                        "--manifest",
                        str(gp.DEFAULT_MANIFEST),
                        "--swift-out",
                        str(swift_out),
                        "--rust-out",
                        str(rust_out),
                        "--check",
                    ]
                ),
                1,
            )


if __name__ == "__main__":
    unittest.main()
