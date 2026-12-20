//! Embedded stylesheet and theme/print CSS generation for exported HTML
//! documents and static vault sites.

use crate::{ExportTheme, PrintMargins, PrintPaperSize};

/// Base export stylesheet included at compile time.
///
/// Plain CSS that works in every current browser engine (Safari, Chrome, Edge,
/// Firefox) without script, fonts, or network access. Colours are custom
/// properties so the dark palette and print styles only swap values.
#[cfg(test)]
const EXPORT_CSS: &str = include_str!("styles/export.css");

/// Closing `</title>` plus the embedded base `<style>` block shared by
/// single-file HTML exports, SVG wrappers, and static vault sites.
pub(crate) const DOCUMENT_MIDDLE: &str = concat!(
    "</title>\n<style>\n",
    include_str!("styles/export.css"),
    "</style>\n",
);

pub(crate) fn build_theme_and_print_css(
    theme: ExportTheme,
    paper_size: Option<PrintPaperSize>,
    margins: Option<PrintMargins>,
) -> String {
    let mut css = String::new();
    match theme {
        ExportTheme::Auto => {}
        ExportTheme::Light => {
            css.push_str(
                ":root { color-scheme: light; --text: #1f2328; --muted: #59636e; --bg: #ffffff; --subtle: #f6f8fa; --border: #d1d9e0; --link: #0969da; --mark: #fff8c5; --accent: #b91c1c; --note: #0969da; --tip: #1a7f37; --important: #8250df; --warning: #9a6700; --caution: #cf222e; --cyan: #0a8f8c; --orange: #c2410c; --gray: #6e7781; --task-in-progress: var(--note); --task-cancelled: var(--muted); --task-deferred: var(--orange); --task-scheduled: var(--cyan); --task-question: var(--warning); --task-important: var(--important); --hl-keyword: #cf222e; --hl-string: #0a3069; --hl-number: #0550ae; --hl-comment: #59636e; --hl-function: #8250df; --hl-type: #953800; --hl-constant: #0550ae; --hl-variable: #1f2328; --hl-operator: #cf222e; --hl-punctuation: #59636e; --hl-attribute: #116329; --md-canvas: #fafbfc; --md-node-bg: #ffffff; --md-node-stroke: #0969da; --md-accent-stroke: #0a8f8c; --md-muted-stroke: #8c959f; --md-edge: #0969da; --md-edge-accent: #1a7f37; --md-note-bg: #fff8c5; --md-gantt-bg: #f6f8fa; --md-gantt-done: #1a7f37; --md-gantt-active: #0969da; --md-gantt-crit: #cf222e; }\n",
            );
        }
        ExportTheme::Dark => {
            css.push_str(
                "@media screen { :root { color-scheme: dark; --text: #e6edf3; --muted: #9198a1; --bg: #0d1117; --subtle: #151b23; --border: #3d444d; --link: #4493f8; --mark: #bb800926; --accent: #f87171; --note: #4493f8; --tip: #3fb950; --important: #ab7df8; --warning: #d29922; --caution: #f85149; --cyan: #2cc7c3; --orange: #fb923c; --gray: #9198a1; --task-in-progress: var(--note); --task-cancelled: var(--muted); --task-deferred: var(--orange); --task-scheduled: var(--cyan); --task-question: var(--warning); --task-important: var(--important); --hl-keyword: #ff7b72; --hl-string: #a5d6ff; --hl-number: #79c0ff; --hl-comment: #8b949e; --hl-function: #d2a8ff; --hl-type: #ffa657; --hl-constant: #79c0ff; --hl-variable: #e6edf3; --hl-operator: #ff7b72; --hl-punctuation: #9198a1; --hl-attribute: #7ee787; --md-canvas: #060e20; --md-node-bg: #131b2e; --md-node-stroke: #38bdf8; --md-accent-stroke: #34d399; --md-muted-stroke: #3e484f; --md-edge: #38bdf8; --md-edge-accent: #34d399; --md-note-bg: #222a3d; --md-gantt-bg: #131b2e; --md-gantt-done: #34d399; --md-gantt-active: #38bdf8; --md-gantt-crit: #f87171; } }\n",
            );
        }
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
    use super::{build_theme_and_print_css, DOCUMENT_MIDDLE, EXPORT_CSS};
    use crate::{ExportTheme, PrintMargins, PrintPaperSize};

    #[test]
    fn stylesheet_includes_reduced_motion_override() {
        assert!(EXPORT_CSS.contains("@media (prefers-reduced-motion: reduce)"));
        assert!(
            EXPORT_CSS.contains(".anchor, details.callout > summary::after { transition: none; }")
        );
        assert!(DOCUMENT_MIDDLE.contains(EXPORT_CSS));
    }

    #[test]
    fn stylesheet_defines_data_task_tokens_and_rules() {
        for token in [
            "--task-in-progress:",
            "--task-cancelled:",
            "--task-deferred:",
            "--task-scheduled:",
            "--task-question:",
            "--task-important:",
        ] {
            assert!(EXPORT_CSS.contains(token), "missing token {token}");
        }
        for selector in [
            "input[type=\"checkbox\"][data-task=\"/\"]",
            "input[type=\"checkbox\"][data-task=\"-\"]",
            "input[type=\"checkbox\"][data-task=\">\"]",
            "input[type=\"checkbox\"][data-task=\"<\"]",
            "input[type=\"checkbox\"][data-task=\"?\"]",
            "input[type=\"checkbox\"][data-task=\"!\"]",
        ] {
            assert!(EXPORT_CSS.contains(selector), "missing selector {selector}");
        }
    }

    #[test]
    fn stylesheet_underlines_footnote_links_and_styles_endnotes() {
        assert!(EXPORT_CSS.contains(
            ".footnote-reference a, .footnote-reference a:not(:hover) { text-decoration: underline;"
        ));
        assert!(!EXPORT_CSS.contains(".footnote-reference a { text-decoration: none; }"));
        assert!(EXPORT_CSS.contains(".footnotes {"));
        assert!(EXPORT_CSS.contains(".footnote-backref"));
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
