//! Embedded stylesheet and theme/print CSS generation for exported HTML
//! documents and static vault sites.

use std::sync::LazyLock;

use crate::{palette, ExportTheme, PrintMargins, PrintPaperSize};

/// Base export component rules included at compile time.
const DOCUMENT_RULES_CSS: &str = include_str!("styles/export.css");

/// Component rules for `prefers-contrast: more`; the tokens are the
/// high-contrast palettes generated from [`palette::ThemePalette`].
const DOCUMENT_HIGH_CONTRAST_RULES_CSS: &str = "@media (prefers-contrast: more) {
  a:focus-visible, summary:focus-visible, input:focus-visible, button:focus-visible, [tabindex]:focus-visible { outline: 2px solid currentColor; outline-offset: 2px; }
  .callout, .tag, pre, .mermaid-diagram, th, td { border-width: 1.5px; }
}
";

/// Component rules inside `@media (forced-colors: active)`, after its system
/// colour tokens.
const DOCUMENT_FORCED_COLORS_RULES_CSS: &str = "  mark { color: MarkText; }
  a:focus-visible, summary:focus-visible, input:focus-visible, button:focus-visible, [tabindex]:focus-visible { outline: 2px solid Highlight; outline-offset: 2px; }
  .callout, .tag, .site-nav-link.active, .svg-viewer { border: 1px solid ButtonBorder; }
  .callout { border-color: CanvasText; border-inline-start: 4px solid Highlight; }
  .tag { border-color: CanvasText; }
  .svg-viewer { background: Canvas; border-color: CanvasText; }
  .mermaid-svg .md-node { fill: Canvas; stroke: CanvasText; }
  .mermaid-svg .md-node-accent { stroke: Highlight; }
  .mermaid-svg .md-edge, .mermaid-svg .md-lifeline, .mermaid-svg .md-node-divider { stroke: CanvasText; }
  .mermaid-svg .md-arrow { fill: CanvasText; }
  .mermaid-svg .md-label, .mermaid-svg .md-label-muted, .mermaid-svg .md-edge-label, .mermaid-svg .md-er-name, .mermaid-svg .md-er-type, .mermaid-svg .md-subgraph-title { fill: CanvasText; }
";

const DOCUMENT_PRINT_RULES_CSS: &str = r#"  body { max-width: none; padding: 0; }
  .anchor, .footnote-backref { display: none; }
  .mermaid-source { display: none; }
  input[type="checkbox"][data-task] { background: none; }
  .footnote-reference a, .footnote-reference a:not(:hover) { text-decoration: underline; }
  .svg-viewer { background: var(--bg); }
  .table-wrap { overflow: visible; }
  table { width: 100%; }
  a[href^="http"]::after { content: " (" attr(href) ")"; font-size: .85em; color: var(--muted); overflow-wrap: anywhere; }
  pre { white-space: pre-wrap; }
  pre, blockquote, table, img, figure { break-inside: avoid; }
  h1, h2, h3, h4, h5, h6 { break-after: avoid; }
"#;

/// Plain CSS that works in every current browser engine (Safari, Chrome,
/// Edge, Firefox) without script, fonts, or network access. All color tokens
/// are generated from [`palette::ThemePalette`] and cached once per process.
///
/// Order matters. Token blocks come first; the component rules for
/// `prefers-contrast` and `forced-colors` come after [`DOCUMENT_RULES_CSS`]
/// so they win over the base rules they adjust; `@media print` is last so
/// paper always gets the full print palette, whatever the reader's screen
/// preferences.
pub(crate) fn document_middle() -> &'static str {
    static DOCUMENT_MIDDLE: LazyLock<String> = LazyLock::new(|| {
        let mut css = String::with_capacity(16 * 1024);
        css.push_str("</title>\n<style>\n:root {\n  color-scheme: light dark;\n  ");
        palette::ThemePalette::LIGHT.write_css_vars(&mut css);
        css.push_str(
            "\n  font: 1.0625rem/1.65 -apple-system, BlinkMacSystemFont, \"Segoe UI\", \"Helvetica Neue\", Helvetica, Arial, sans-serif;\n  \
             -webkit-text-size-adjust: 100%; text-size-adjust: 100%;\n}\n\
             @media screen and (prefers-color-scheme: dark) {\n  :root {\n    ",
        );
        palette::ThemePalette::DARK.write_css_vars(&mut css);
        css.push_str(
            "\n  }\n}\n\
             @media (prefers-contrast: more) {\n  :root {\n    ",
        );
        palette::ThemePalette::HIGH_CONTRAST_LIGHT.write_css_vars(&mut css);
        css.push_str(
            "\n  }\n}\n\
             @media screen and (prefers-color-scheme: dark) and (prefers-contrast: more) {\n  :root {\n    ",
        );
        palette::ThemePalette::HIGH_CONTRAST_DARK.write_css_vars(&mut css);
        css.push_str("\n  }\n}\n");
        css.push_str(DOCUMENT_RULES_CSS);
        css.push_str(&format!(
            ".svg-viewer {{ display: flex; justify-content: center; padding: 1.25rem; border: 1px solid var(--border); border-radius: 10px; background: {}; }}\n",
            palette::ThemePalette::LIGHT.bg
        ));
        css.push_str(DOCUMENT_HIGH_CONTRAST_RULES_CSS);
        css.push_str("@media (forced-colors: active) {\n  :root {\n    ");
        css.push_str(palette::ThemePalette::forced_colors_css_vars());
        css.push_str("\n  }\n");
        css.push_str(DOCUMENT_FORCED_COLORS_RULES_CSS);
        css.push_str("}\n");
        css.push_str("@media print {\n  :root { color-scheme: light; ");
        palette::ThemePalette::PRINT.write_css_vars(&mut css);
        css.push_str(" font-size: 11pt; }\n");
        css.push_str(DOCUMENT_PRINT_RULES_CSS);
        css.push_str("}\n</style>\n");
        css
    });
    &DOCUMENT_MIDDLE
}

static LIGHT_THEME_OVERRIDE_CSS: LazyLock<String> = LazyLock::new(|| {
    let mut css = String::with_capacity(2048);
    css.push_str("@media screen { :root { color-scheme: light; ");
    palette::ThemePalette::LIGHT.write_css_vars(&mut css);
    css.push_str(" } }\n@media screen and (prefers-contrast: more) { :root { ");
    palette::ThemePalette::HIGH_CONTRAST_LIGHT.write_css_vars(&mut css);
    css.push_str(" } }\n@media (forced-colors: active) { :root { ");
    css.push_str(palette::ThemePalette::forced_colors_css_vars());
    css.push_str(" } }\n");
    css
});

static DARK_THEME_OVERRIDE_CSS: LazyLock<String> = LazyLock::new(|| {
    let mut css = String::with_capacity(2048);
    css.push_str("@media screen { :root { color-scheme: dark; ");
    palette::ThemePalette::DARK.write_css_vars(&mut css);
    css.push_str(" } }\n@media screen and (prefers-contrast: more) { :root { ");
    palette::ThemePalette::HIGH_CONTRAST_DARK.write_css_vars(&mut css);
    css.push_str(" } }\n@media (forced-colors: active) { :root { ");
    css.push_str(palette::ThemePalette::forced_colors_css_vars());
    css.push_str(" } }\n");
    css
});

pub(crate) fn build_theme_and_print_css(
    theme: ExportTheme,
    paper_size: Option<PrintPaperSize>,
    margins: Option<PrintMargins>,
) -> String {
    let mut css = String::new();
    match theme {
        ExportTheme::Auto => {}
        ExportTheme::Light => css.push_str(&LIGHT_THEME_OVERRIDE_CSS),
        ExportTheme::Dark => css.push_str(&DARK_THEME_OVERRIDE_CSS),
    }
    if paper_size.is_some() || margins.is_some() {
        let size_css = match paper_size.unwrap_or_default() {
            PrintPaperSize::Letter => "letter",
            PrintPaperSize::A4 => "A4",
            PrintPaperSize::Legal => "legal",
        };
        let margin_css = match margins.unwrap_or_default() {
            PrintMargins::Default => "0.75in",
            PrintMargins::Narrow => "0.4in",
            PrintMargins::Wide => "1.1in",
        };
        css.push_str(&format!(
            "@page {{ size: {size_css}; margin: {margin_css}; }}\n"
        ));
    }
    css
}

#[cfg(test)]
mod tests {
    use super::{build_theme_and_print_css, document_middle, DOCUMENT_RULES_CSS};
    use crate::{ExportTheme, PrintMargins, PrintPaperSize};

    #[test]
    fn stylesheet_includes_reduced_motion_override() {
        let middle = document_middle();
        assert!(DOCUMENT_RULES_CSS.contains("@media (prefers-reduced-motion: reduce)"));
        assert!(DOCUMENT_RULES_CSS
            .contains("@media (prefers-reduced-motion: no-preference) {\n  .anchor {"));
        assert!(middle.contains(DOCUMENT_RULES_CSS));
    }

    #[test]
    fn stylesheet_defines_data_task_tokens_and_rules() {
        let middle = document_middle();
        for token in [
            "--task-in-progress:",
            "--task-cancelled:",
            "--task-deferred:",
            "--task-scheduled:",
            "--task-question:",
            "--task-important:",
        ] {
            assert!(middle.contains(token), "missing token {token}");
        }
        for selector in [
            "input[type=\"checkbox\"][data-task=\"/\"]",
            "input[type=\"checkbox\"][data-task=\"-\"]",
            "input[type=\"checkbox\"][data-task=\">\"]",
            "input[type=\"checkbox\"][data-task=\"<\"]",
            "input[type=\"checkbox\"][data-task=\"?\"]",
            "input[type=\"checkbox\"][data-task=\"!\"]",
        ] {
            assert!(
                DOCUMENT_RULES_CSS.contains(selector),
                "missing selector {selector}"
            );
        }
    }

    #[test]
    fn stylesheet_underlines_footnote_links_and_styles_endnotes() {
        assert!(DOCUMENT_RULES_CSS.contains(
            ".footnote-reference a, .footnote-reference a:not(:hover) { text-decoration: underline;"
        ));
        assert!(!DOCUMENT_RULES_CSS.contains(".footnote-reference a { text-decoration: none; }"));
        assert!(DOCUMENT_RULES_CSS.contains(".footnotes {"));
        assert!(DOCUMENT_RULES_CSS.contains(".footnote-backref"));
    }

    #[test]
    fn theme_and_print_css_includes_task_tokens_and_page_rules() {
        let light = build_theme_and_print_css(ExportTheme::Light, None, None);
        assert!(light.contains("--task-in-progress:"));
        let dark = build_theme_and_print_css(
            ExportTheme::Dark,
            Some(PrintPaperSize::A4),
            Some(PrintMargins::Narrow),
        );
        assert!(dark.contains("--task-in-progress:"));
        assert!(dark.contains("@page { size: A4; margin: 0.4in; }"));
    }
}
