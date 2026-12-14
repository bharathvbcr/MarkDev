//! Safe SVG builder primitives shared across all seven Mermaid diagram engines.
//!
//! All shapes and arrows are emitted as inline static geometry (no `<defs>`,
//! `<marker id="...">`, or `url(#...)`), eliminating ID collisions across
//! multiple diagrams on a page and keeping the SVG allowlist strictly free of
//! `url(...)` attribute values.

use std::fmt::Write as _;

/// Color theme for standalone SVG output (used by native preview and Quick Look).
///
/// HTML export passes `None` so the exported stylesheet's CSS variables and
/// `prefers-color-scheme` media queries style the diagram dynamically.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MermaidTheme {
    Light,
    Dark,
}

/// Resolved color palette for a [`MermaidTheme`].
#[derive(Clone, Copy, Debug)]
pub struct MermaidPalette {
    pub canvas: &'static str,
    pub node_bg: &'static str,
    pub node_stroke: &'static str,
    pub accent_stroke: &'static str,
    pub muted_stroke: &'static str,
    pub border: &'static str,
    pub subtle: &'static str,
    pub text: &'static str,
    pub muted: &'static str,
    pub edge: &'static str,
    pub edge_accent: &'static str,
    pub note_bg: &'static str,
    pub gantt_bg: &'static str,
    pub gantt_done: &'static str,
    pub gantt_active: &'static str,
    pub gantt_crit: &'static str,
    pub gantt_section: &'static str,
}

impl MermaidTheme {
    pub const fn palette(self) -> MermaidPalette {
        match self {
            Self::Light => MermaidPalette {
                canvas: "#fafbfc",
                node_bg: "#ffffff",
                node_stroke: "#0969da",
                accent_stroke: "#0a8f8c",
                muted_stroke: "#8c959f",
                border: "#d0d7de",
                subtle: "#f6f8fa",
                text: "#1f2328",
                muted: "#656d76",
                edge: "#0969da",
                edge_accent: "#1a7f37",
                note_bg: "#fff8c5",
                gantt_bg: "#f6f8fa",
                gantt_done: "#1a7f37",
                gantt_active: "#0969da",
                gantt_crit: "#cf222e",
                gantt_section: "#eaeef2",
            },
            Self::Dark => MermaidPalette {
                canvas: "#141821",
                node_bg: "#1e2433",
                node_stroke: "#38bdf8",
                accent_stroke: "#34d399",
                muted_stroke: "#64748b",
                border: "#334155",
                subtle: "#1a2030",
                text: "#e2e8f0",
                muted: "#94a3b8",
                edge: "#38bdf8",
                edge_accent: "#34d399",
                note_bg: "#263042",
                gantt_bg: "#1a2030",
                gantt_done: "#34d399",
                gantt_active: "#38bdf8",
                gantt_crit: "#f87171",
                gantt_section: "#242c3d",
            },
        }
    }
}

const SANS_FONT: &str = "-apple-system, BlinkMacSystemFont, Helvetica, Arial, sans-serif";
const MONO_FONT: &str = "SFMono-Regular, Menlo, Consolas, monospace";

fn presentation_attrs(class: &str, palette: Option<MermaidPalette>) -> String {
    let Some(p) = palette else {
        return String::new();
    };
    let mut fill: Option<&str> = None;
    let mut fill_opacity: Option<&str> = None;
    let mut stroke: Option<&str> = None;
    let mut stroke_width: Option<&str> = None;
    let mut stroke_dasharray: Option<&str> = None;
    let mut stroke_linecap: Option<&str> = None;
    let mut stroke_linejoin: Option<&str> = None;
    let mut font_family: Option<&str> = None;
    let mut font_size: Option<&str> = None;
    let mut font_weight: Option<&str> = None;

    for token in class.split_whitespace() {
        match token {
            "md-node" => {
                fill = Some(p.node_bg);
                stroke = Some(p.node_stroke);
                stroke_width = Some("1.35");
            }
            "md-node-accent" => {
                stroke = Some(p.accent_stroke);
            }
            "md-node-muted" => {
                stroke = Some(p.muted_stroke);
                stroke_width = Some("1");
            }
            "md-node-divider" => {
                fill = Some("none");
                stroke = Some(p.border);
                stroke_width = Some("1");
            }
            "md-subgraph" => {
                fill = Some(p.subtle);
                fill_opacity = Some("0.65");
                stroke = Some(p.border);
                stroke_width = Some("1");
                stroke_dasharray = Some("4 3");
            }
            "md-subgraph-title" => {
                fill = Some(p.muted);
                font_size = Some("11");
                font_weight = Some("600");
                font_family = Some(MONO_FONT);
            }
            "md-label" => {
                fill = Some(p.text);
                font_size = Some("13");
                font_weight = Some("500");
                font_family = Some(SANS_FONT);
            }
            "md-label-bold" => {
                font_weight = Some("650");
            }
            "md-label-muted" => {
                fill = Some(p.muted);
                font_size = Some("12");
                font_family = Some(SANS_FONT);
            }
            "md-edge" => {
                fill = Some("none");
                stroke = Some(p.edge);
                stroke_width = Some("1.5");
                stroke_linecap = Some("round");
                stroke_linejoin = Some("round");
            }
            "md-edge-accent" => {
                stroke = Some(p.edge_accent);
            }
            "md-edge-dashed" => {
                stroke_dasharray = Some("5 3");
            }
            "md-edge-thick" => {
                stroke_width = Some("2.6");
            }
            "md-lifeline" => {
                fill = Some("none");
                stroke = Some(p.border);
                stroke_width = Some("1");
                stroke_dasharray = Some("4 4");
            }
            "md-arrow" => {
                fill = Some(p.edge);
                stroke = Some("none");
            }
            "md-uml-hollow" => {
                fill = Some(p.canvas);
                stroke = Some(p.edge);
                stroke_width = Some("1.4");
            }
            "md-edge-label-bg" => {
                fill = Some(p.canvas);
                stroke = Some(p.border);
                stroke_width = Some("0.75");
            }
            "md-edge-label" => {
                fill = Some(p.muted);
                font_size = Some("11.5");
                font_family = Some(MONO_FONT);
            }
            "md-note-box" => {
                fill = Some(p.note_bg);
                stroke = Some(p.border);
                stroke_width = Some("1");
            }
            "md-er-key" => {
                fill = Some(p.node_stroke);
                font_size = Some("11");
                font_weight = Some("600");
                font_family = Some(MONO_FONT);
            }
            "md-er-key-accent" => {
                fill = Some(p.accent_stroke);
            }
            "md-er-type" => {
                fill = Some(p.muted);
                font_size = Some("11.5");
                font_family = Some(MONO_FONT);
            }
            "md-er-name" => {
                fill = Some(p.text);
                font_size = Some("12");
                font_family = Some(MONO_FONT);
            }
            "md-er-circle" => {
                fill = Some(p.canvas);
                stroke = Some(p.edge_accent);
                stroke_width = Some("1.5");
            }
            "md-state-start" => {
                fill = Some(p.node_stroke);
                stroke = Some("none");
            }
            "md-state-end-outer" => {
                fill = Some(p.canvas);
                stroke = Some(p.node_stroke);
                stroke_width = Some("1.5");
            }
            "md-gantt-bg" | "md-xy-bg" => {
                fill = Some(p.gantt_bg);
                stroke = Some(p.border);
                stroke_width = Some("1");
            }
            "md-gantt-grid" | "md-xy-grid" => {
                fill = Some("none");
                stroke = Some(p.border);
                stroke_width = Some("0.75");
                stroke_dasharray = Some("3 3");
            }
            "md-gantt-section" => {
                fill = Some(p.gantt_section);
                stroke = Some("none");
            }
            "md-gantt-bar" | "md-xy-bar" => {
                fill = Some(p.node_stroke);
                fill_opacity = Some("0.82");
                stroke = Some(p.node_stroke);
                stroke_width = Some("1");
            }
            "md-gantt-done" => {
                fill = Some(p.gantt_done);
                fill_opacity = Some("0.75");
                stroke = Some(p.gantt_done);
                stroke_width = Some("1");
            }
            "md-gantt-active" => {
                fill = Some(p.gantt_active);
                fill_opacity = Some("0.92");
                stroke = Some(p.gantt_active);
                stroke_width = Some("1.2");
            }
            "md-gantt-crit" => {
                fill = Some(p.gantt_crit);
                fill_opacity = Some("0.85");
                stroke = Some(p.gantt_crit);
                stroke_width = Some("1.2");
            }
            "md-xy-axis" => {
                fill = Some("none");
                stroke = Some(p.muted);
                stroke_width = Some("1.2");
            }
            "md-xy-line" => {
                fill = Some("none");
                stroke = Some(p.edge_accent);
                stroke_width = Some("2.2");
                stroke_linecap = Some("round");
                stroke_linejoin = Some("round");
            }
            "md-xy-point" => {
                fill = Some(p.edge_accent);
                stroke = Some(p.canvas);
                stroke_width = Some("1.5");
            }
            _ => {}
        }
    }

    let mut out = String::new();
    if let Some(v) = fill {
        let _ = write!(out, r#" fill="{v}""#);
    }
    if let Some(v) = fill_opacity {
        let _ = write!(out, r#" fill-opacity="{v}""#);
    }
    if let Some(v) = stroke {
        let _ = write!(out, r#" stroke="{v}""#);
    }
    if let Some(v) = stroke_width {
        let _ = write!(out, r#" stroke-width="{v}""#);
    }
    if let Some(v) = stroke_dasharray {
        let _ = write!(out, r#" stroke-dasharray="{v}""#);
    }
    if let Some(v) = stroke_linecap {
        let _ = write!(out, r#" stroke-linecap="{v}""#);
    }
    if let Some(v) = stroke_linejoin {
        let _ = write!(out, r#" stroke-linejoin="{v}""#);
    }
    if let Some(v) = font_family {
        let _ = write!(out, r#" font-family="{v}""#);
    }
    if let Some(v) = font_size {
        let _ = write!(out, r#" font-size="{v}""#);
    }
    if let Some(v) = font_weight {
        let _ = write!(out, r#" font-weight="{v}""#);
    }
    out
}

/// Maximum characters kept in a single rendered text label.
pub const MAX_LABEL_CHARS: usize = 160;

/// Escapes text for safe inclusion inside XML/SVG element bodies or double-quoted attributes.
pub fn escape_xml(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            '\0' => {}
            _ => out.push(ch),
        }
    }
    out
}

/// Normalizes a diagram label: trims whitespace, collapses control chars, and
/// caps length at [`MAX_LABEL_CHARS`] with an ellipsis if truncated.
pub fn clean_label(raw: &str) -> String {
    let trimmed = raw.trim();
    // Strip surrounding matching quotes if present.
    let unquoted = if trimmed.len() >= 2
        && ((trimmed.starts_with('"') && trimmed.ends_with('"'))
            || (trimmed.starts_with('\'') && trimmed.ends_with('\'')))
    {
        &trimmed[1..trimmed.len() - 1]
    } else {
        trimmed
    };
    let mut out = String::new();
    let mut count = 0usize;
    for ch in unquoted.chars() {
        if ch.is_control() {
            if ch == '\n' || ch == '\t' {
                out.push(' ');
                count += 1;
            }
            continue;
        }
        if count >= MAX_LABEL_CHARS {
            out.push('…');
            break;
        }
        out.push(ch);
        count += 1;
    }
    out.trim().to_owned()
}

/// Estimates the rendered width of `text` in SVG pixels for a given font size.
pub fn estimate_text_width(text: &str, font_size: f64) -> f64 {
    let mut units = 0.0_f64;
    for ch in text.chars() {
        let factor = match ch {
            'i' | 'l' | 'I' | '!' | '.' | ',' | ':' | ';' | '|' | '\'' => 0.34,
            'f' | 'j' | 'r' | 't' | '(' | ')' | '[' | ']' | ' ' => 0.42,
            'm' | 'w' | 'M' | 'W' => 0.85,
            c if c.is_ascii_uppercase() => 0.68,
            c if c.is_ascii() => 0.58,
            _ => 0.9,
        };
        units += factor;
    }
    (units * font_size).ceil()
}

/// Formats a floating-point coordinate cleanly to at most one decimal place.
pub fn fmt_num(v: f64) -> String {
    let rounded = (v * 10.0).round() / 10.0;
    if (rounded - rounded.round()).abs() < 1e-6 {
        format!("{}", rounded.round() as i64)
    } else {
        format!("{rounded:.1}")
    }
}

/// Accumulates static SVG elements into a `<svg>` root.
pub struct SvgBuilder {
    width: f64,
    height: f64,
    aria_label: String,
    palette: Option<MermaidPalette>,
    body: String,
}

impl SvgBuilder {
    pub fn new(width: f64, height: f64, aria_label: impl Into<String>) -> Self {
        Self::with_theme(width, height, aria_label, None)
    }

    pub fn with_theme(
        width: f64,
        height: f64,
        aria_label: impl Into<String>,
        theme: Option<MermaidTheme>,
    ) -> Self {
        let width = width.max(120.0);
        let height = height.max(60.0);
        let palette = theme.map(MermaidTheme::palette);
        let mut body = String::with_capacity(2048);
        if let Some(p) = palette {
            let _ = write!(
                body,
                r#"<rect x="0" y="0" width="{}" height="{}" rx="8" fill="{}" />"#,
                fmt_num(width),
                fmt_num(height),
                p.canvas
            );
        }
        Self {
            width,
            height,
            aria_label: clean_label(&aria_label.into()),
            palette,
            body,
        }
    }

    pub fn rect(&mut self, x: f64, y: f64, w: f64, h: f64, rx: f64, class: &str) {
        let style = presentation_attrs(class, self.palette);
        let _ = write!(
            self.body,
            r#"<rect x="{}" y="{}" width="{}" height="{}" rx="{}" class="{}"{} />"#,
            fmt_num(x),
            fmt_num(y),
            fmt_num(w),
            fmt_num(h),
            fmt_num(rx),
            class,
            style
        );
    }

    pub fn circle(&mut self, cx: f64, cy: f64, r: f64, class: &str) {
        let style = presentation_attrs(class, self.palette);
        let _ = write!(
            self.body,
            r#"<circle cx="{}" cy="{}" r="{}" class="{}"{} />"#,
            fmt_num(cx),
            fmt_num(cy),
            fmt_num(r),
            class,
            style
        );
    }

    pub fn line(&mut self, x1: f64, y1: f64, x2: f64, y2: f64, class: &str) {
        let style = presentation_attrs(class, self.palette);
        let _ = write!(
            self.body,
            r#"<line x1="{}" y1="{}" x2="{}" y2="{}" class="{}"{} />"#,
            fmt_num(x1),
            fmt_num(y1),
            fmt_num(x2),
            fmt_num(y2),
            class,
            style
        );
    }

    pub fn path(&mut self, d: &str, class: &str) {
        let style = presentation_attrs(class, self.palette);
        let _ = write!(
            self.body,
            r#"<path d="{}" class="{}"{} />"#,
            d, class, style
        );
    }

    pub fn polygon(&mut self, points: &[(f64, f64)], class: &str) {
        let mut pts = String::new();
        for (idx, (x, y)) in points.iter().enumerate() {
            if idx > 0 {
                pts.push(' ');
            }
            let _ = write!(pts, "{},{}", fmt_num(*x), fmt_num(*y));
        }
        let style = presentation_attrs(class, self.palette);
        let _ = write!(
            self.body,
            r#"<polygon points="{}" class="{}"{} />"#,
            pts, class, style
        );
    }

    pub fn text(&mut self, x: f64, y: f64, content: &str, anchor: &str, class: &str) {
        let style = presentation_attrs(class, self.palette);
        let _ = write!(
            self.body,
            r#"<text x="{}" y="{}" text-anchor="{}" dominant-baseline="central" class="{}"{}>{}</text>"#,
            fmt_num(x),
            fmt_num(y),
            anchor,
            class,
            style,
            escape_xml(content)
        );
    }

    /// Draws a filled triangular arrowhead whose tip is at `(x2, y2)` pointing
    /// along the direction from `(x1, y1)` to `(x2, y2)`.
    pub fn arrowhead(&mut self, x1: f64, y1: f64, x2: f64, y2: f64, size: f64, class: &str) {
        let dx = x2 - x1;
        let dy = y2 - y1;
        let len = (dx * dx + dy * dy).sqrt();
        if len < 0.001 {
            return;
        }
        let ux = dx / len;
        let uy = dy / len;
        let px = -uy;
        let py = ux;
        let base_x = x2 - ux * size;
        let base_y = y2 - uy * size;
        let half_w = size * 0.45;
        self.polygon(
            &[
                (x2, y2),
                (base_x + px * half_w, base_y + py * half_w),
                (base_x - px * half_w, base_y - py * half_w),
            ],
            class,
        );
    }

    /// Draws an open (hollow) UML triangle arrowhead for inheritance / realization.
    pub fn hollow_triangle(&mut self, x1: f64, y1: f64, x2: f64, y2: f64, size: f64, class: &str) {
        let dx = x2 - x1;
        let dy = y2 - y1;
        let len = (dx * dx + dy * dy).sqrt();
        if len < 0.001 {
            return;
        }
        let ux = dx / len;
        let uy = dy / len;
        let px = -uy;
        let py = ux;
        let base_x = x2 - ux * size;
        let base_y = y2 - uy * size;
        let half_w = size * 0.55;
        self.polygon(
            &[
                (x2, y2),
                (base_x + px * half_w, base_y + py * half_w),
                (base_x - px * half_w, base_y - py * half_w),
            ],
            class,
        );
    }

    /// Draws a UML diamond marker at `(x2, y2)` oriented from `(x1, y1)`.
    pub fn diamond_marker(&mut self, x1: f64, y1: f64, x2: f64, y2: f64, size: f64, class: &str) {
        let dx = x2 - x1;
        let dy = y2 - y1;
        let len = (dx * dx + dy * dy).sqrt();
        if len < 0.001 {
            return;
        }
        let ux = dx / len;
        let uy = dy / len;
        let px = -uy;
        let py = ux;
        let mid_x = x2 - ux * (size * 0.6);
        let mid_y = y2 - uy * (size * 0.6);
        let tail_x = x2 - ux * (size * 1.2);
        let tail_y = y2 - uy * (size * 1.2);
        let half_w = size * 0.42;
        self.polygon(
            &[
                (x2, y2),
                (mid_x + px * half_w, mid_y + py * half_w),
                (tail_x, tail_y),
                (mid_x - px * half_w, mid_y - py * half_w),
            ],
            class,
        );
    }

    /// Draws a small centered pill badge for an edge label.
    pub fn edge_label(&mut self, cx: f64, cy: f64, label: &str) {
        if label.is_empty() {
            return;
        }
        let tw = estimate_text_width(label, 11.5);
        let w = tw + 12.0;
        let h = 20.0;
        self.rect(cx - w / 2.0, cy - h / 2.0, w, h, 4.0, "md-edge-label-bg");
        self.text(cx, cy, label, "middle", "md-edge-label");
    }

    pub fn finish(self) -> String {
        let w = fmt_num(self.width);
        let h = fmt_num(self.height);
        let mut out = String::with_capacity(self.body.len() + 192);
        let _ = write!(
            out,
            r#"<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="{}" viewBox="0 0 {} {}" width="{}" height="{}" class="mermaid-svg">{}</svg>"#,
            escape_xml(&self.aria_label),
            w,
            h,
            w,
            h,
            self.body
        );
        out
    }
}
