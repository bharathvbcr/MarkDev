"""Unit tests for WCAG 2.2 accessibility and static site checks in tools/docs/check_site.py."""

from __future__ import annotations

import unittest

import check_site


VALID_CSS = """
:root {
  --background: #f5f5f7;
  --ink: #1d1d1f;
  --muted: #626267;
  --line: rgb(0 0 0 / 11%);
  --control-border: #6e6e73;
  --accent: #0058b0;
  --accent-fill: #006edb;
  --selection: rgb(0 122 255 / 12%);
  --surface: #ffffff;
  --panel: #ededf0;
  --glass: rgb(245 245 247 / 78%);
}
@media screen and (prefers-color-scheme: dark) {
  :root {
    --background: #1b1b1d;
    --ink: #f5f5f7;
    --muted: #a9a9b0;
    --line: rgb(255 255 255 / 14%);
    --control-border: #8e8e93;
    --accent: #70b7ff;
    --selection: rgb(10 132 255 / 20%);
    --surface: #222224;
    --panel: #303033;
    --glass: rgb(48 48 51 / 78%);
  }
}
body { font: 1rem/1.65 sans-serif; }
.demo-controls { border: 1px solid var(--control-border); }
.demo-controls button[aria-pressed=true] { border: 1px solid var(--accent); }
@media (prefers-contrast: more) {
  :root { --line: currentColor; --muted: var(--ink); --glass: var(--panel); --accent: #004c99; }
}
@media screen and (prefers-color-scheme: dark) and (prefers-contrast: more) {
  :root { --accent: #94cbff; }
}
@media (forced-colors: active) {
  :root { forced-color-adjust: auto; }
  .primary, .demo-controls { border: 1px solid ButtonBorder; }
  .demo-controls button[aria-pressed=true] { border: 1px solid Highlight; }
  .status-dot, .terminal-cursor { background: CanvasText; }
}
@media print {
  :root {
    --background: #ffffff;
    --ink: #1d1d1f;
    --muted: #626267;
    --accent: #0058b0;
  }
}
"""


class CheckSiteAccessibilityTests(unittest.TestCase):
    def test_live_website_passes_all_checks(self):
        self.assertEqual(check_site.main(), 0)

    def test_valid_css_passes(self):
        errors = []
        check_site.check_css_accessibility(VALID_CSS, errors)
        self.assertEqual(errors, [])

    def test_valid_css_inside_cascade_layers_passes(self):
        layered = "@layer tokens, components;\n@layer tokens {\n" + VALID_CSS + "\n}\n"
        errors = []
        check_site.check_css_accessibility(layered, errors)
        self.assertEqual(errors, [])

    def test_checks_still_apply_inside_cascade_layers(self):
        bad_css = VALID_CSS.replace("--accent: #0058b0;", "--accent: #0066cc;", 1)
        layered = "@layer tokens, components;\n@layer tokens {\n" + bad_css + "\n}\n"
        errors = []
        check_site.check_css_accessibility(layered, errors)
        self.assertIn("[light] --accent on --selection", "\n".join(errors))

    def test_layer_statement_does_not_swallow_the_next_block(self):
        css = "@layer tokens, components;\n" + VALID_CSS
        errors = []
        check_site.check_css_accessibility(css, errors)
        self.assertEqual(errors, [])

    def test_rejects_low_contrast_light_accent_on_selection(self):
        bad_css = VALID_CSS.replace("--accent: #0058b0;", "--accent: #0066cc;", 1)
        errors = []
        check_site.check_css_accessibility(bad_css, errors)
        joined = "\n".join(errors)
        self.assertIn("[light] --accent on --selection", joined)

    def test_rejects_low_contrast_high_contrast_accent_on_selection(self):
        bad_css = VALID_CSS.replace("--accent: #004c99;", "--accent: #0066cc;")
        errors = []
        check_site.check_css_accessibility(bad_css, errors)
        joined = "\n".join(errors)
        self.assertIn("[high-contrast-light] --accent on --selection", joined)

    def test_rejects_low_contrast_control_border(self):
        bad_css = VALID_CSS.replace("--control-border: #6e6e73;", "--control-border: #d8d8dc;")
        errors = []
        check_site.check_css_accessibility(bad_css, errors)
        joined = "\n".join(errors)
        self.assertIn("--control-border on --surface", joined)

    def test_rejects_px_font_sizes_and_shorthand(self):
        bad_css = VALID_CSS + "\n.eyebrow { font-size: 10px; }\nh1 { font: 600 48px/1.1 sans-serif; }\n"
        errors = []
        check_site.check_css_accessibility(bad_css, errors)
        joined = "\n".join(errors)
        self.assertIn("fixed px font size not allowed (font-size: 10px)", joined)
        self.assertIn("fixed px font size not allowed (font: 600 48px/1.1 sans-serif)", joined)

    def test_rejects_unscoped_dark_mode_media_query(self):
        bad_css = VALID_CSS.replace(
            "@media screen and (prefers-color-scheme: dark)",
            "@media (prefers-color-scheme: dark)",
            1,
        )
        errors = []
        check_site.check_css_accessibility(bad_css, errors)
        joined = "\n".join(errors)
        self.assertIn("must be scoped to screen", joined)

    def test_rejects_missing_print_token_reset(self):
        bad_css = VALID_CSS.replace(
            """@media print {
  :root {
    --background: #ffffff;
    --ink: #1d1d1f;
    --muted: #626267;
    --accent: #0058b0;
  }
}""",
            "@media print { .site-header { display: none; } }",
        )
        errors = []
        check_site.check_css_accessibility(bad_css, errors)
        joined = "\n".join(errors)
        self.assertIn("@media print must explicitly reset light tokens", joined)

    def test_rejects_missing_forced_colors_block(self):
        bad_css = VALID_CSS.split("@media (forced-colors: active)")[0] + """
@media print {
  :root {
    --background: #ffffff;
    --ink: #1d1d1f;
    --muted: #626267;
    --accent: #0058b0;
  }
}
"""
        errors = []
        check_site.check_css_accessibility(bad_css, errors)
        joined = "\n".join(errors)
        self.assertIn("missing @media (forced-colors: active) block", joined)

    def test_rejects_prohibited_aria_label_on_generic_div_and_span(self):
        html = """<!doctype html><html><head><title>Test</title></head><body>
        <main><h1>Hi</h1>
          <div aria-label="Bad div">Content</div>
          <span aria-labelledby="x">Bad span</span>
          <div role="generic" aria-label="Still bad">Content</div>
          <div role="group" aria-label="Valid group">OK</div>
        </main></body></html>"""
        page = check_site.Page(html)
        self.assertEqual(len(page.aria_violations), 3)
        self.assertIn("<div", page.aria_violations[0])
        self.assertIn("<span", page.aria_violations[1])
        self.assertIn("<div", page.aria_violations[2])

    def test_rejects_unhidden_decorative_unicode_glyphs(self):
        html = """<!doctype html><html><head><title>Test</title></head><body>
        <main><h1>Hi</h1>
          <p>⌑ Field notes</p>
          <p>▤ Note</p>
          <p>404 · Not found</p>
          <p><span aria-hidden="true">⌑</span> <span aria-hidden="true">▤</span> <span aria-hidden="true">·</span> OK</p>
        </main></body></html>"""
        page = check_site.Page(html)
        self.assertEqual(len(page.unhidden_glyphs), 3)
        joined = "\n".join(page.unhidden_glyphs)
        self.assertIn("'⌑'", joined)
        self.assertIn("'▤'", joined)
        self.assertIn("'·'", joined)


if __name__ == "__main__":
    unittest.main()
