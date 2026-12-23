//! Typed sRGB color palette and CSS/SVG token generator for MarkDev exports.
//!
//! All HTML documents, static sites, print stylesheets, and standalone Mermaid
//! SVGs derive their colors from [`ThemePalette`] constants defined here. Every
//! token pair and `color-mix(in srgb, ...)` composite is verified against WCAG
//! 2.2 Level AA contrast requirements in the unit test suite.

use std::fmt::{self, Write as _};

/// An sRGB color with 8-bit channels and alpha (`255` = opaque).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Rgba {
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

impl Rgba {
    /// Creates an opaque sRGB color (`a = 255`).
    pub const fn rgb(r: u8, g: u8, b: u8) -> Self {
        Self { r, g, b, a: 255 }
    }

    /// Creates an sRGB color with an explicit alpha channel.
    pub const fn new(r: u8, g: u8, b: u8, a: u8) -> Self {
        Self { r, g, b, a }
    }

    /// Alpha-composites `self` over an opaque background `bg` in sRGB space.
    pub fn composite_over(self, bg: Rgba) -> Rgba {
        if self.a == 255 {
            return self;
        }
        let alpha = f64::from(self.a) / 255.0;
        self.mix_srgb(alpha, bg)
    }

    /// Computes CSS `color-mix(in srgb, self (weight*100)%, other)` assuming
    /// opaque endpoints (or pre-composited colors).
    pub fn mix_srgb(self, weight: f64, other: Rgba) -> Rgba {
        let w1 = weight.clamp(0.0, 1.0);
        let w2 = 1.0 - w1;
        let blend = |a: u8, b: u8| -> u8 {
            (f64::from(a) * w1 + f64::from(b) * w2)
                .round()
                .clamp(0.0, 255.0) as u8
        };
        Rgba::rgb(
            blend(self.r, other.r),
            blend(self.g, other.g),
            blend(self.b, other.b),
        )
    }

    /// Computes WCAG 2.2 relative luminance `L` in `[0.0, 1.0]`.
    pub fn relative_luminance(self) -> f64 {
        fn channel(v: u8) -> f64 {
            let c = f64::from(v) / 255.0;
            if c <= 0.04045 {
                c / 12.92
            } else {
                ((c + 0.055) / 1.055).powf(2.4)
            }
        }
        0.2126 * channel(self.r) + 0.7152 * channel(self.g) + 0.0722 * channel(self.b)
    }

    /// Computes WCAG 2.2 contrast ratio `(L1 + 0.05) / (L2 + 0.05)` between `fg`
    /// (composited over `bg` if translucent) and opaque `bg`.
    pub fn contrast_ratio(fg: Rgba, bg: Rgba) -> f64 {
        let fg_opaque = fg.composite_over(bg);
        let l1 = fg_opaque.relative_luminance();
        let l2 = bg.relative_luminance();
        let (hi, lo) = if l1 >= l2 { (l1, l2) } else { (l2, l1) };
        (hi + 0.05) / (lo + 0.05)
    }
}

impl fmt::Display for Rgba {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.a == 255 {
            write!(f, "#{:02x}{:02x}{:02x}", self.r, self.g, self.b)
        } else {
            write!(
                f,
                "#{:02x}{:02x}{:02x}{:02x}",
                self.r, self.g, self.b, self.a
            )
        }
    }
}

/// Complete, type-checked color token set for MarkDev HTML and SVG exports.
///
/// Adding a token here forces every built-in theme variant (`LIGHT`, `DARK`,
/// `HIGH_CONTRAST_LIGHT`, `HIGH_CONTRAST_DARK`, and `PRINT`) to provide a value
/// at compile time.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ThemePalette {
    // Semantic document tokens
    pub text: Rgba,
    pub muted: Rgba,
    pub bg: Rgba,
    pub subtle: Rgba,
    pub border: Rgba,
    pub link: Rgba,
    pub mark: Rgba,
    pub accent: Rgba,

    // Callout / semantic accent tokens
    pub note: Rgba,
    pub tip: Rgba,
    pub important: Rgba,
    pub warning: Rgba,
    pub caution: Rgba,
    pub cyan: Rgba,
    pub orange: Rgba,
    pub gray: Rgba,

    // Syntax highlighting tokens (--hl-*)
    pub hl_keyword: Rgba,
    pub hl_string: Rgba,
    pub hl_number: Rgba,
    pub hl_comment: Rgba,
    pub hl_function: Rgba,
    pub hl_type: Rgba,
    pub hl_constant: Rgba,
    pub hl_variable: Rgba,
    pub hl_operator: Rgba,
    pub hl_punctuation: Rgba,
    pub hl_attribute: Rgba,

    // Mermaid diagram tokens (--md-*)
    pub md_canvas: Rgba,
    pub md_node_bg: Rgba,
    pub md_node_stroke: Rgba,
    pub md_accent_stroke: Rgba,
    pub md_muted_stroke: Rgba,
    pub md_edge: Rgba,
    pub md_edge_accent: Rgba,
    pub md_note_bg: Rgba,
    pub md_gantt_bg: Rgba,
    pub md_gantt_done: Rgba,
    pub md_gantt_active: Rgba,
    pub md_gantt_crit: Rgba,
}

impl ThemePalette {
    /// Default light-mode palette meeting WCAG 2.2 Level AA across text,
    /// borders, static site chrome, syntax tokens, callouts, and Mermaid SVGs.
    pub const LIGHT: Self = Self {
        text: Rgba::rgb(0x1f, 0x23, 0x28),
        muted: Rgba::rgb(0x57, 0x60, 0x6a),
        bg: Rgba::rgb(0xff, 0xff, 0xff),
        subtle: Rgba::rgb(0xf6, 0xf8, 0xfa),
        border: Rgba::rgb(0x76, 0x7f, 0x89),
        link: Rgba::rgb(0x05, 0x50, 0xae),
        mark: Rgba::rgb(0xff, 0xf8, 0xc5),
        accent: Rgba::rgb(0xb9, 0x1c, 0x1c),

        note: Rgba::rgb(0x05, 0x50, 0xae),
        tip: Rgba::rgb(0x11, 0x63, 0x29),
        important: Rgba::rgb(0x66, 0x39, 0xba),
        warning: Rgba::rgb(0x7a, 0x50, 0x00),
        caution: Rgba::rgb(0xb9, 0x1c, 0x1c),
        cyan: Rgba::rgb(0x05, 0x66, 0x64),
        orange: Rgba::rgb(0x9a, 0x34, 0x12),
        gray: Rgba::rgb(0x57, 0x60, 0x6a),

        hl_keyword: Rgba::rgb(0xb9, 0x1c, 0x1c),
        hl_string: Rgba::rgb(0x0a, 0x30, 0x69),
        hl_number: Rgba::rgb(0x05, 0x50, 0xae),
        hl_comment: Rgba::rgb(0x57, 0x60, 0x6a),
        hl_function: Rgba::rgb(0x66, 0x39, 0xba),
        hl_type: Rgba::rgb(0x8c, 0x33, 0x00),
        hl_constant: Rgba::rgb(0x05, 0x50, 0xae),
        hl_variable: Rgba::rgb(0x1f, 0x23, 0x28),
        hl_operator: Rgba::rgb(0xb9, 0x1c, 0x1c),
        hl_punctuation: Rgba::rgb(0x57, 0x60, 0x6a),
        hl_attribute: Rgba::rgb(0x11, 0x63, 0x29),

        md_canvas: Rgba::rgb(0xfa, 0xfb, 0xfc),
        md_node_bg: Rgba::rgb(0xff, 0xff, 0xff),
        md_node_stroke: Rgba::rgb(0x05, 0x50, 0xae),
        md_accent_stroke: Rgba::rgb(0x05, 0x66, 0x64),
        md_muted_stroke: Rgba::rgb(0x6e, 0x77, 0x81),
        md_edge: Rgba::rgb(0x05, 0x50, 0xae),
        md_edge_accent: Rgba::rgb(0x11, 0x63, 0x29),
        md_note_bg: Rgba::rgb(0xff, 0xf8, 0xc5),
        md_gantt_bg: Rgba::rgb(0xf6, 0xf8, 0xfa),
        md_gantt_done: Rgba::rgb(0x11, 0x63, 0x29),
        md_gantt_active: Rgba::rgb(0x05, 0x50, 0xae),
        md_gantt_crit: Rgba::rgb(0xb9, 0x1c, 0x1c),
    };

    /// Default dark-mode palette meeting WCAG 2.2 Level AA across all screen
    /// surfaces and standalone Mermaid SVGs.
    pub const DARK: Self = Self {
        text: Rgba::rgb(0xe6, 0xed, 0xf3),
        muted: Rgba::rgb(0x9a, 0xa3, 0xad),
        bg: Rgba::rgb(0x0d, 0x11, 0x17),
        subtle: Rgba::rgb(0x15, 0x1b, 0x23),
        border: Rgba::rgb(0x76, 0x83, 0x90),
        link: Rgba::rgb(0x58, 0xa6, 0xff),
        mark: Rgba::new(0xbb, 0x80, 0x09, 0x26),
        accent: Rgba::rgb(0xf8, 0x71, 0x71),

        note: Rgba::rgb(0x58, 0xa6, 0xff),
        tip: Rgba::rgb(0x3f, 0xb9, 0x50),
        important: Rgba::rgb(0xbc, 0x8c, 0xff),
        warning: Rgba::rgb(0xd2, 0x99, 0x22),
        caution: Rgba::rgb(0xff, 0x7b, 0x72),
        cyan: Rgba::rgb(0x2d, 0xd4, 0xbf),
        orange: Rgba::rgb(0xfb, 0x92, 0x3c),
        gray: Rgba::rgb(0x9a, 0xa3, 0xad),

        hl_keyword: Rgba::rgb(0xff, 0x7b, 0x72),
        hl_string: Rgba::rgb(0xa5, 0xd6, 0xff),
        hl_number: Rgba::rgb(0x79, 0xc0, 0xff),
        hl_comment: Rgba::rgb(0x9a, 0xa3, 0xad),
        hl_function: Rgba::rgb(0xd2, 0xa8, 0xff),
        hl_type: Rgba::rgb(0xff, 0xa6, 0x57),
        hl_constant: Rgba::rgb(0x79, 0xc0, 0xff),
        hl_variable: Rgba::rgb(0xe6, 0xed, 0xf3),
        hl_operator: Rgba::rgb(0xff, 0x7b, 0x72),
        hl_punctuation: Rgba::rgb(0x9a, 0xa3, 0xad),
        hl_attribute: Rgba::rgb(0x7e, 0xe7, 0x87),

        md_canvas: Rgba::rgb(0x0d, 0x11, 0x17),
        md_node_bg: Rgba::rgb(0x16, 0x1b, 0x22),
        md_node_stroke: Rgba::rgb(0x58, 0xa6, 0xff),
        md_accent_stroke: Rgba::rgb(0x34, 0xd3, 0x99),
        md_muted_stroke: Rgba::rgb(0x8b, 0x94, 0x9e),
        md_edge: Rgba::rgb(0x58, 0xa6, 0xff),
        md_edge_accent: Rgba::rgb(0x34, 0xd3, 0x99),
        md_note_bg: Rgba::rgb(0x2b, 0x26, 0x18),
        md_gantt_bg: Rgba::rgb(0x16, 0x1b, 0x22),
        md_gantt_done: Rgba::rgb(0x34, 0xd3, 0x99),
        md_gantt_active: Rgba::rgb(0x58, 0xa6, 0xff),
        md_gantt_crit: Rgba::rgb(0xff, 0x7b, 0x72),
    };

    /// High-contrast light palette for `@media screen and (prefers-contrast: more)`.
    pub const HIGH_CONTRAST_LIGHT: Self = Self {
        text: Rgba::rgb(0x0e, 0x11, 0x16),
        muted: Rgba::rgb(0x3d, 0x44, 0x4d),
        bg: Rgba::rgb(0xff, 0xff, 0xff),
        subtle: Rgba::rgb(0xf0, 0xf3, 0xf6),
        border: Rgba::rgb(0x4d, 0x55, 0x5e),
        link: Rgba::rgb(0x03, 0x49, 0xb4),
        mark: Rgba::rgb(0xff, 0xec, 0x99),
        accent: Rgba::rgb(0xa0, 0x11, 0x1f),

        note: Rgba::rgb(0x03, 0x49, 0xb4),
        tip: Rgba::rgb(0x02, 0x4c, 0x1a),
        important: Rgba::rgb(0x51, 0x25, 0x98),
        warning: Rgba::rgb(0x60, 0x3b, 0x00),
        caution: Rgba::rgb(0xa0, 0x11, 0x1f),
        cyan: Rgba::rgb(0x02, 0x4f, 0x4e),
        orange: Rgba::rgb(0x7c, 0x28, 0x08),
        gray: Rgba::rgb(0x3d, 0x44, 0x4d),

        hl_keyword: Rgba::rgb(0xa0, 0x11, 0x1f),
        hl_string: Rgba::rgb(0x03, 0x25, 0x63),
        hl_number: Rgba::rgb(0x03, 0x49, 0xb4),
        hl_comment: Rgba::rgb(0x3d, 0x44, 0x4d),
        hl_function: Rgba::rgb(0x51, 0x25, 0x98),
        hl_type: Rgba::rgb(0x70, 0x2c, 0x00),
        hl_constant: Rgba::rgb(0x03, 0x49, 0xb4),
        hl_variable: Rgba::rgb(0x0e, 0x11, 0x16),
        hl_operator: Rgba::rgb(0xa0, 0x11, 0x1f),
        hl_punctuation: Rgba::rgb(0x3d, 0x44, 0x4d),
        hl_attribute: Rgba::rgb(0x02, 0x4c, 0x1a),

        md_canvas: Rgba::rgb(0xff, 0xff, 0xff),
        md_node_bg: Rgba::rgb(0xff, 0xff, 0xff),
        md_node_stroke: Rgba::rgb(0x03, 0x49, 0xb4),
        md_accent_stroke: Rgba::rgb(0x02, 0x4f, 0x4e),
        md_muted_stroke: Rgba::rgb(0x4d, 0x55, 0x5e),
        md_edge: Rgba::rgb(0x03, 0x49, 0xb4),
        md_edge_accent: Rgba::rgb(0x02, 0x4c, 0x1a),
        md_note_bg: Rgba::rgb(0xff, 0xec, 0x99),
        md_gantt_bg: Rgba::rgb(0xf0, 0xf3, 0xf6),
        md_gantt_done: Rgba::rgb(0x02, 0x4c, 0x1a),
        md_gantt_active: Rgba::rgb(0x03, 0x49, 0xb4),
        md_gantt_crit: Rgba::rgb(0xa0, 0x11, 0x1f),
    };

    /// High-contrast dark palette for
    /// `@media screen and (prefers-color-scheme: dark) and (prefers-contrast: more)`.
    pub const HIGH_CONTRAST_DARK: Self = Self {
        text: Rgba::rgb(0xff, 0xff, 0xff),
        muted: Rgba::rgb(0xc9, 0xd1, 0xd9),
        bg: Rgba::rgb(0x0a, 0x0c, 0x10),
        subtle: Rgba::rgb(0x16, 0x1b, 0x22),
        border: Rgba::rgb(0x9e, 0xa7, 0xb3),
        link: Rgba::rgb(0x79, 0xc0, 0xff),
        mark: Rgba::new(0x9e, 0x6a, 0x03, 0x4d),
        accent: Rgba::rgb(0xff, 0x94, 0x92),

        note: Rgba::rgb(0x79, 0xc0, 0xff),
        tip: Rgba::rgb(0x56, 0xd3, 0x64),
        important: Rgba::rgb(0xd2, 0xa8, 0xff),
        warning: Rgba::rgb(0xf0, 0xb7, 0x2f),
        caution: Rgba::rgb(0xff, 0x94, 0x92),
        cyan: Rgba::rgb(0x5e, 0xea, 0xd4),
        orange: Rgba::rgb(0xff, 0xb7, 0x57),
        gray: Rgba::rgb(0xc9, 0xd1, 0xd9),

        hl_keyword: Rgba::rgb(0xff, 0x94, 0x92),
        hl_string: Rgba::rgb(0xad, 0xdc, 0xff),
        hl_number: Rgba::rgb(0x91, 0xcb, 0xff),
        hl_comment: Rgba::rgb(0xc9, 0xd1, 0xd9),
        hl_function: Rgba::rgb(0xdb, 0xb7, 0xff),
        hl_type: Rgba::rgb(0xff, 0xb7, 0x57),
        hl_constant: Rgba::rgb(0x91, 0xcb, 0xff),
        hl_variable: Rgba::rgb(0xff, 0xff, 0xff),
        hl_operator: Rgba::rgb(0xff, 0x94, 0x92),
        hl_punctuation: Rgba::rgb(0xc9, 0xd1, 0xd9),
        hl_attribute: Rgba::rgb(0x7e, 0xe7, 0x87),

        md_canvas: Rgba::rgb(0x0a, 0x0c, 0x10),
        md_node_bg: Rgba::rgb(0x16, 0x1b, 0x22),
        md_node_stroke: Rgba::rgb(0x79, 0xc0, 0xff),
        md_accent_stroke: Rgba::rgb(0x56, 0xd3, 0x64),
        md_muted_stroke: Rgba::rgb(0xb1, 0xba, 0xc4),
        md_edge: Rgba::rgb(0x79, 0xc0, 0xff),
        md_edge_accent: Rgba::rgb(0x56, 0xd3, 0x64),
        md_note_bg: Rgba::rgb(0x34, 0x2b, 0x0f),
        md_gantt_bg: Rgba::rgb(0x16, 0x1b, 0x22),
        md_gantt_done: Rgba::rgb(0x56, 0xd3, 0x64),
        md_gantt_active: Rgba::rgb(0x79, 0xc0, 0xff),
        md_gantt_crit: Rgba::rgb(0xff, 0x94, 0x92),
    };

    /// Complete print palette emitted inside `@media print` so every syntax
    /// highlight, callout, border, and diagram token prints legibly on white
    /// paper even when the user's OS is in dark mode.
    pub const PRINT: Self = Self {
        text: Rgba::rgb(0x00, 0x00, 0x00),
        muted: Rgba::rgb(0x42, 0x42, 0x42),
        bg: Rgba::rgb(0xff, 0xff, 0xff),
        subtle: Rgba::rgb(0xf5, 0xf5, 0xf5),
        border: Rgba::rgb(0x6e, 0x6e, 0x6e),
        link: Rgba::rgb(0x05, 0x48, 0x9c),
        mark: Rgba::rgb(0xff, 0xf2, 0xa8),
        accent: Rgba::rgb(0x99, 0x1b, 0x1b),

        note: Rgba::rgb(0x05, 0x48, 0x9c),
        tip: Rgba::rgb(0x14, 0x5a, 0x28),
        important: Rgba::rgb(0x5b, 0x2c, 0x98),
        warning: Rgba::rgb(0x6e, 0x47, 0x00),
        caution: Rgba::rgb(0x99, 0x1b, 0x1b),
        cyan: Rgba::rgb(0x06, 0x5a, 0x58),
        orange: Rgba::rgb(0x8a, 0x2e, 0x0b),
        gray: Rgba::rgb(0x42, 0x42, 0x42),

        hl_keyword: Rgba::rgb(0x99, 0x1b, 0x1b),
        hl_string: Rgba::rgb(0x0a, 0x2e, 0x5c),
        hl_number: Rgba::rgb(0x05, 0x48, 0x9c),
        hl_comment: Rgba::rgb(0x42, 0x42, 0x42),
        hl_function: Rgba::rgb(0x5b, 0x2c, 0x98),
        hl_type: Rgba::rgb(0x7a, 0x2e, 0x00),
        hl_constant: Rgba::rgb(0x05, 0x48, 0x9c),
        hl_variable: Rgba::rgb(0x00, 0x00, 0x00),
        hl_operator: Rgba::rgb(0x99, 0x1b, 0x1b),
        hl_punctuation: Rgba::rgb(0x42, 0x42, 0x42),
        hl_attribute: Rgba::rgb(0x14, 0x5a, 0x28),

        md_canvas: Rgba::rgb(0xff, 0xff, 0xff),
        md_node_bg: Rgba::rgb(0xff, 0xff, 0xff),
        md_node_stroke: Rgba::rgb(0x11, 0x11, 0x11),
        md_accent_stroke: Rgba::rgb(0x2e, 0x2e, 0x2e),
        md_muted_stroke: Rgba::rgb(0x59, 0x59, 0x59),
        md_edge: Rgba::rgb(0x11, 0x11, 0x11),
        md_edge_accent: Rgba::rgb(0x22, 0x22, 0x22),
        md_note_bg: Rgba::rgb(0xf5, 0xf5, 0xf5),
        md_gantt_bg: Rgba::rgb(0xff, 0xff, 0xff),
        md_gantt_done: Rgba::rgb(0x2e, 0x2e, 0x2e),
        md_gantt_active: Rgba::rgb(0x11, 0x11, 0x11),
        md_gantt_crit: Rgba::rgb(0x00, 0x00, 0x00),
    };

    /// All five built-in palettes with human-readable labels for testing.
    pub const ALL: [(&'static str, Self); 5] = [
        ("LIGHT", Self::LIGHT),
        ("DARK", Self::DARK),
        ("HIGH_CONTRAST_LIGHT", Self::HIGH_CONTRAST_LIGHT),
        ("HIGH_CONTRAST_DARK", Self::HIGH_CONTRAST_DARK),
        ("PRINT", Self::PRINT),
    ];

    /// Appends every CSS custom property declaration for this palette to `out`.
    pub fn write_css_vars(&self, out: &mut String) {
        let _ = write!(
            out,
            "--text: {}; --muted: {}; --bg: {}; --subtle: {}; \
             --border: {}; --link: {}; --mark: {}; --accent: {}; \
             --note: {}; --tip: {}; --important: {}; --warning: {}; --caution: {}; \
             --cyan: {}; --orange: {}; --gray: {}; \
             --task-in-progress: var(--note); --task-cancelled: var(--muted); --task-deferred: var(--orange); \
             --task-scheduled: var(--cyan); --task-question: var(--warning); --task-important: var(--important); \
             --hl-keyword: {}; --hl-string: {}; --hl-number: {}; --hl-comment: {}; \
             --hl-function: {}; --hl-type: {}; --hl-constant: {}; --hl-variable: {}; \
             --hl-operator: {}; --hl-punctuation: {}; --hl-attribute: {}; \
             --md-canvas: {}; --md-node-bg: {}; --md-node-stroke: {}; \
             --md-accent-stroke: {}; --md-muted-stroke: {}; --md-edge: {}; \
             --md-edge-accent: {}; --md-note-bg: {}; --md-gantt-bg: {}; \
             --md-gantt-done: {}; --md-gantt-active: {}; --md-gantt-crit: {};",
            self.text,
            self.muted,
            self.bg,
            self.subtle,
            self.border,
            self.link,
            self.mark,
            self.accent,
            self.note,
            self.tip,
            self.important,
            self.warning,
            self.caution,
            self.cyan,
            self.orange,
            self.gray,
            self.hl_keyword,
            self.hl_string,
            self.hl_number,
            self.hl_comment,
            self.hl_function,
            self.hl_type,
            self.hl_constant,
            self.hl_variable,
            self.hl_operator,
            self.hl_punctuation,
            self.hl_attribute,
            self.md_canvas,
            self.md_node_bg,
            self.md_node_stroke,
            self.md_accent_stroke,
            self.md_muted_stroke,
            self.md_edge,
            self.md_edge_accent,
            self.md_note_bg,
            self.md_gantt_bg,
            self.md_gantt_done,
            self.md_gantt_active,
            self.md_gantt_crit,
        );
    }

    /// CSS custom property mappings for `@media (forced-colors: active)` using
    /// standard CSS System Colors so OS forced-color themes preserve legibility.
    pub const fn forced_colors_css_vars() -> &'static str {
        "--text: CanvasText; --muted: CanvasText; --bg: Canvas; --subtle: Canvas; \
         --border: CanvasText; --link: LinkText; --mark: Mark; --accent: Highlight; \
         --note: LinkText; --tip: CanvasText; --important: Highlight; --warning: CanvasText; --caution: CanvasText; \
         --cyan: CanvasText; --orange: CanvasText; --gray: GrayText; \
         --task-in-progress: var(--note); --task-cancelled: var(--muted); --task-deferred: var(--orange); \
         --task-scheduled: var(--cyan); --task-question: var(--warning); --task-important: var(--important); \
         --hl-keyword: CanvasText; --hl-string: CanvasText; --hl-number: CanvasText; --hl-comment: GrayText; \
         --hl-function: CanvasText; --hl-type: CanvasText; --hl-constant: CanvasText; --hl-variable: CanvasText; \
         --hl-operator: CanvasText; --hl-punctuation: GrayText; --hl-attribute: CanvasText; \
         --md-canvas: Canvas; --md-node-bg: Canvas; --md-node-stroke: CanvasText; \
         --md-accent-stroke: Highlight; --md-muted-stroke: CanvasText; --md-edge: CanvasText; \
         --md-edge-accent: Highlight; --md-note-bg: Canvas; --md-gantt-bg: Canvas; \
         --md-gantt-done: Highlight; --md-gantt-active: Highlight; --md-gantt-crit: CanvasText;"
    }
}

#[cfg(test)]
mod tests {
    use super::{Rgba, ThemePalette};

    const MIN_TEXT_CONTRAST: f64 = 4.5;
    const MIN_NON_TEXT_CONTRAST: f64 = 3.0;

    fn assert_contrast(
        palette_name: &str,
        label: &str,
        fg: Rgba,
        bg: Rgba,
        min_ratio: f64,
        failures: &mut Vec<String>,
    ) {
        let ratio = Rgba::contrast_ratio(fg, bg);
        if ratio < min_ratio {
            failures.push(format!(
                "{palette_name} | {label}: {fg} on {bg} = {ratio:.2}:1 (min {min_ratio:.1}:1)"
            ));
        }
    }

    #[test]
    fn all_theme_palettes_pass_wcag_2_2_aa_text_border_diagram_and_color_mix_contrast() {
        let mut failures = Vec::new();

        for (name, p) in ThemePalette::ALL {
            let mark_over_bg = p.mark.composite_over(p.bg);
            let even_row = p.subtle.mix_srgb(0.60, p.bg);
            let nav_hover = p.link.mix_srgb(0.10, p.subtle);
            let nav_active = p.link.mix_srgb(0.12, p.subtle);
            let tag_bg = p.link.mix_srgb(0.12, p.bg);
            let mermaid_source_pre = p.subtle.mix_srgb(0.85, p.bg);
            let mermaid_fallback_bg = p.caution.mix_srgb(0.06, p.subtle);
            let mermaid_fallback_border = p.caution.mix_srgb(0.45, p.border);
            let mermaid_error_border = p.caution.mix_srgb(0.25, p.border);
            let subgraph_bg = p.subtle.mix_srgb(0.55, p.md_canvas);
            let gantt_section_bg = p.border.mix_srgb(0.28, p.md_gantt_bg);

            // WCAG 2.2 SC 1.4.3 — Normal text (>= 4.5:1)
            let text_pairs = [
                ("text on bg", p.text, p.bg),
                ("text on subtle", p.text, p.subtle),
                ("text on mark@bg", p.text, mark_over_bg),
                ("text on tbody even row", p.text, even_row),
                ("text on .site-nav-link:hover", p.text, nav_hover),
                ("text on md_canvas", p.text, p.md_canvas),
                ("text on md_node_bg", p.text, p.md_node_bg),
                ("text on md_note_bg", p.text, p.md_note_bg),
                ("text on md_gantt_bg", p.text, p.md_gantt_bg),
                ("text on md-gantt-section", p.text, gantt_section_bg),
                ("muted on bg", p.muted, p.bg),
                ("muted on subtle", p.muted, p.subtle),
                ("muted on mark@bg", p.muted, mark_over_bg),
                ("muted on md_canvas", p.muted, p.md_canvas),
                ("muted on md-subgraph", p.muted, subgraph_bg),
                ("muted on md_node_bg", p.muted, p.md_node_bg),
                ("link on bg", p.link, p.bg),
                ("link on subtle", p.link, p.subtle),
                ("link on .tag", p.link, tag_bg),
                ("link on .site-nav-link.active", p.link, nav_active),
                ("link on mark@bg", p.link, mark_over_bg),
                (
                    "caution on .mermaid-fallback",
                    p.caution,
                    mermaid_fallback_bg,
                ),
                (
                    "md-er-key (md_node_stroke) on md_node_bg",
                    p.md_node_stroke,
                    p.md_node_bg,
                ),
                (
                    "md-er-key-accent (md_accent_stroke) on md_node_bg",
                    p.md_accent_stroke,
                    p.md_node_bg,
                ),
            ];
            for (label, fg, bg) in text_pairs {
                assert_contrast(name, label, fg, bg, MIN_TEXT_CONTRAST, &mut failures);
            }

            // Callout titles, bodies, and left borders across all callout tokens
            let callouts = [
                ("note", p.note),
                ("tip", p.tip),
                ("important", p.important),
                ("warning", p.warning),
                ("caution", p.caution),
                ("cyan", p.cyan),
                ("orange", p.orange),
                ("gray", p.gray),
            ];
            for (token_name, color) in callouts {
                let callout_bg = color.mix_srgb(0.09, p.bg);
                assert_contrast(
                    name,
                    &format!("callout {token_name} on bg"),
                    color,
                    p.bg,
                    MIN_TEXT_CONTRAST,
                    &mut failures,
                );
                assert_contrast(
                    name,
                    &format!("callout {token_name} on 9% callout tint"),
                    color,
                    callout_bg,
                    MIN_TEXT_CONTRAST,
                    &mut failures,
                );
                assert_contrast(
                    name,
                    &format!("body text on 9% {token_name} callout tint"),
                    p.text,
                    callout_bg,
                    MIN_TEXT_CONTRAST,
                    &mut failures,
                );
                assert_contrast(
                    name,
                    &format!("callout {token_name} left border on bg"),
                    color,
                    p.bg,
                    MIN_NON_TEXT_CONTRAST,
                    &mut failures,
                );
            }

            // Syntax highlighting tokens on pre (subtle), mermaid-source pre, and bg
            let hl_tokens = [
                ("hl_keyword", p.hl_keyword),
                ("hl_string", p.hl_string),
                ("hl_number", p.hl_number),
                ("hl_comment", p.hl_comment),
                ("hl_function", p.hl_function),
                ("hl_type", p.hl_type),
                ("hl_constant", p.hl_constant),
                ("hl_variable", p.hl_variable),
                ("hl_operator", p.hl_operator),
                ("hl_punctuation", p.hl_punctuation),
                ("hl_attribute", p.hl_attribute),
            ];
            for (token_name, color) in hl_tokens {
                assert_contrast(
                    name,
                    &format!("{token_name} on subtle"),
                    color,
                    p.subtle,
                    MIN_TEXT_CONTRAST,
                    &mut failures,
                );
                assert_contrast(
                    name,
                    &format!("{token_name} on .mermaid-source pre"),
                    color,
                    mermaid_source_pre,
                    MIN_TEXT_CONTRAST,
                    &mut failures,
                );
                assert_contrast(
                    name,
                    &format!("{token_name} on bg"),
                    color,
                    p.bg,
                    MIN_TEXT_CONTRAST,
                    &mut failures,
                );
            }

            // WCAG 2.2 SC 1.4.11 — UI boundaries and graphical objects (>= 3.0:1)
            let non_text_pairs = [
                ("border on bg", p.border, p.bg),
                ("border on subtle", p.border, p.subtle),
                ("border on md_canvas", p.border, p.md_canvas),
                ("border on md_node_bg", p.border, p.md_node_bg),
                ("border on md_note_bg", p.border, p.md_note_bg),
                ("border on md_gantt_bg", p.border, p.md_gantt_bg),
                ("accent on bg", p.accent, p.bg),
                ("md_node_stroke on md_canvas", p.md_node_stroke, p.md_canvas),
                (
                    "md_accent_stroke on md_canvas",
                    p.md_accent_stroke,
                    p.md_canvas,
                ),
                (
                    "md_muted_stroke on md_canvas",
                    p.md_muted_stroke,
                    p.md_canvas,
                ),
                (
                    "md_muted_stroke on md_node_bg",
                    p.md_muted_stroke,
                    p.md_node_bg,
                ),
                ("md_edge on md_canvas", p.md_edge, p.md_canvas),
                ("md_edge_accent on md_canvas", p.md_edge_accent, p.md_canvas),
                (
                    ".mermaid-fallback border on bg",
                    mermaid_fallback_border,
                    p.bg,
                ),
                (
                    ".mermaid-fallback border on fallback bg",
                    mermaid_fallback_border,
                    mermaid_fallback_bg,
                ),
                (
                    ".mermaid-error border on fallback bg",
                    mermaid_error_border,
                    mermaid_fallback_bg,
                ),
                (
                    "md-gantt-bar (0.82 opacity) on md_gantt_bg",
                    p.md_node_stroke.mix_srgb(0.82, p.md_gantt_bg),
                    p.md_gantt_bg,
                ),
                (
                    "md-gantt-done (0.75 opacity) on md_gantt_bg",
                    p.md_gantt_done.mix_srgb(0.75, p.md_gantt_bg),
                    p.md_gantt_bg,
                ),
                (
                    "md-gantt-active (0.92 opacity) on md_gantt_bg",
                    p.md_gantt_active.mix_srgb(0.92, p.md_gantt_bg),
                    p.md_gantt_bg,
                ),
                (
                    "md-gantt-crit (0.85 opacity) on md_gantt_bg",
                    p.md_gantt_crit.mix_srgb(0.85, p.md_gantt_bg),
                    p.md_gantt_bg,
                ),
            ];
            for (label, fg, bg) in non_text_pairs {
                assert_contrast(name, label, fg, bg, MIN_NON_TEXT_CONTRAST, &mut failures);
            }
        }

        assert!(
            failures.is_empty(),
            "WCAG 2.2 contrast failures detected:\n{}",
            failures.join("\n")
        );
    }

    #[test]
    fn generated_css_underlines_body_links_for_wcag_1_4_1() {
        let css = crate::document_middle();
        assert!(
            css.contains("a { color: var(--link); text-decoration: underline;"),
            "body links must be underlined by default to satisfy WCAG 2.2 SC 1.4.1"
        );
        assert!(
            !css.contains("a:not(:hover) { text-decoration: none; }"),
            "must not strip default underlines from body links"
        );
        assert!(
            css.contains("a:focus-visible"),
            "links must provide an explicit keyboard focus indicator"
        );
    }

    #[test]
    fn write_css_vars_emits_all_39_tokens_for_every_palette() {
        let expected_tokens = [
            "--text:",
            "--muted:",
            "--bg:",
            "--subtle:",
            "--border:",
            "--link:",
            "--mark:",
            "--accent:",
            "--note:",
            "--tip:",
            "--important:",
            "--warning:",
            "--caution:",
            "--cyan:",
            "--orange:",
            "--gray:",
            "--hl-keyword:",
            "--hl-string:",
            "--hl-number:",
            "--hl-comment:",
            "--hl-function:",
            "--hl-type:",
            "--hl-constant:",
            "--hl-variable:",
            "--hl-operator:",
            "--hl-punctuation:",
            "--hl-attribute:",
            "--md-canvas:",
            "--md-node-bg:",
            "--md-node-stroke:",
            "--md-accent-stroke:",
            "--md-muted-stroke:",
            "--md-edge:",
            "--md-edge-accent:",
            "--md-note-bg:",
            "--md-gantt-bg:",
            "--md-gantt-done:",
            "--md-gantt-active:",
            "--md-gantt-crit:",
        ];
        for (name, palette) in ThemePalette::ALL {
            let mut css = String::new();
            palette.write_css_vars(&mut css);
            for token in expected_tokens {
                assert!(
                    css.contains(token),
                    "{name} palette CSS missing token {token}"
                );
            }
        }
        let forced = ThemePalette::forced_colors_css_vars();
        for token in expected_tokens {
            assert!(
                forced.contains(token),
                "forced-colors CSS missing token {token}"
            );
        }
    }
}
