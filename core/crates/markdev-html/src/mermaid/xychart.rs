//! Pure-Rust Mermaid XY Chart (`xychart` / `xychart-beta`) parser and SVG renderer.

use std::fmt::Write as _;

use super::svg::{clean_label, estimate_text_width, fmt_num, MermaidTheme, SvgBuilder};
use super::{MermaidError, MAX_EDGES, MAX_NODES};

#[derive(Clone, Debug)]
enum XAxis {
    Categories(Vec<String>),
    Numeric { min: f64, max: f64 },
}

#[derive(Clone, Debug)]
enum SeriesKind {
    Bar,
    Line,
}

#[derive(Clone, Debug)]
struct Series {
    kind: SeriesKind,
    values: Vec<f64>,
}

pub fn render(source: &str, theme: Option<MermaidTheme>) -> Result<String, MermaidError> {
    let mut lines = source
        .lines()
        .map(strip_comment)
        .map(str::trim)
        .filter(|l| !l.is_empty());

    let header = lines
        .next()
        .ok_or_else(|| MermaidError::Parse("empty xychart diagram".into()))?;
    let header_word = header
        .split_whitespace()
        .next()
        .unwrap_or("")
        .trim_end_matches(';');
    if !header_word.eq_ignore_ascii_case("xychart-beta")
        && !header_word.eq_ignore_ascii_case("xychart")
    {
        return Err(MermaidError::Parse(format!(
            "expected `xychart-beta` or `xychart` header, found `{header}`"
        )));
    }

    let mut title = String::new();
    let mut x_label = String::new();
    let mut y_label = String::new();
    let mut x_axis: Option<XAxis> = None;
    let mut y_range: Option<(f64, f64)> = None;
    let mut series: Vec<Series> = Vec::new();
    let mut total_points = 0usize;

    for line in lines {
        if let Some(rest) = strip_prefix_ci(line, "title ") {
            title = clean_label(rest);
            continue;
        }
        if let Some(rest) = strip_prefix_ci(line, "x-axis ") {
            let (lbl, axis) = parse_x_axis(rest)?;
            if !lbl.is_empty() {
                x_label = lbl;
            }
            if let Some(a) = axis {
                if let XAxis::Categories(ref cats) = a {
                    if cats.len() > MAX_NODES {
                        return Err(MermaidError::BudgetExceeded(format!(
                            "xychart x-axis exceeds maximum of {MAX_NODES} categories"
                        )));
                    }
                }
                x_axis = Some(a);
            }
            continue;
        }
        if let Some(rest) = strip_prefix_ci(line, "y-axis ") {
            let (lbl, range) = parse_y_axis(rest)?;
            if !lbl.is_empty() {
                y_label = lbl;
            }
            if let Some(r) = range {
                y_range = Some(r);
            }
            continue;
        }
        if let Some(rest) = strip_prefix_ci(line, "bar ") {
            let values = parse_number_list(rest)?;
            if series.len() >= MAX_EDGES {
                return Err(MermaidError::BudgetExceeded(format!(
                    "xychart exceeds maximum of {MAX_EDGES} series"
                )));
            }
            total_points += values.len();
            if total_points > MAX_NODES * 4 {
                return Err(MermaidError::BudgetExceeded(format!(
                    "xychart exceeds maximum of {} data points",
                    MAX_NODES * 4
                )));
            }
            series.push(Series {
                kind: SeriesKind::Bar,
                values,
            });
            continue;
        }
        if let Some(rest) = strip_prefix_ci(line, "line ") {
            let values = parse_number_list(rest)?;
            if series.len() >= MAX_EDGES {
                return Err(MermaidError::BudgetExceeded(format!(
                    "xychart exceeds maximum of {MAX_EDGES} series"
                )));
            }
            total_points += values.len();
            if total_points > MAX_NODES * 4 {
                return Err(MermaidError::BudgetExceeded(format!(
                    "xychart exceeds maximum of {} data points",
                    MAX_NODES * 4
                )));
            }
            series.push(Series {
                kind: SeriesKind::Line,
                values,
            });
            continue;
        }
        return Err(MermaidError::Parse(format!(
            "unrecognized xychart statement `{line}`"
        )));
    }

    if series.is_empty() {
        return Err(MermaidError::Parse(
            "xychart contains no `bar` or `line` data series".into(),
        ));
    }

    let max_len = series.iter().map(|s| s.values.len()).max().unwrap_or(0);
    if max_len == 0 {
        return Err(MermaidError::Parse(
            "xychart data series must contain at least one value".into(),
        ));
    }
    if max_len > MAX_NODES {
        return Err(MermaidError::BudgetExceeded(format!(
            "xychart series exceeds maximum of {MAX_NODES} data points"
        )));
    }

    let resolved_x =
        x_axis.unwrap_or_else(|| XAxis::Categories((1..=max_len).map(|i| i.to_string()).collect()));

    Ok(draw_xychart(
        &title,
        &x_label,
        &y_label,
        &resolved_x,
        y_range,
        &series,
        theme,
    ))
}

fn strip_comment(line: &str) -> &str {
    match line.find("%%") {
        Some(pos) => &line[..pos],
        None => line,
    }
}

fn strip_prefix_ci<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    if s.len() >= prefix.len() && s[..prefix.len()].eq_ignore_ascii_case(prefix) {
        Some(&s[prefix.len()..])
    } else {
        None
    }
}

fn extract_leading_label(input: &str) -> (String, &str) {
    let trimmed = input.trim();
    if let Some(rest) = trimmed.strip_prefix('"') {
        if let Some(end) = rest.find('"') {
            return (clean_label(&rest[..end]), rest[end + 1..].trim());
        }
    }
    if let Some(rest) = trimmed.strip_prefix('\'') {
        if let Some(end) = rest.find('\'') {
            return (clean_label(&rest[..end]), rest[end + 1..].trim());
        }
    }
    // Check if there is an unquoted label before `[` or before `min --> max`.
    if let Some(bracket) = trimmed.find('[') {
        let before = trimmed[..bracket].trim();
        return (clean_label(before), &trimmed[bracket..]);
    }
    if let Some(arrow) = trimmed.find("-->") {
        let before_arrow = trimmed[..arrow].trim();
        // Last whitespace token before `-->` is the min number.
        if let Some(split_pos) = before_arrow.rfind(char::is_whitespace) {
            let label = before_arrow[..split_pos].trim();
            let range_part = trimmed[split_pos..].trim();
            return (clean_label(label), range_part);
        }
        return (String::new(), trimmed);
    }
    (clean_label(trimmed), "")
}

fn parse_range(rest: &str) -> Result<(f64, f64), MermaidError> {
    let Some((lhs, rhs)) = rest.split_once("-->") else {
        return Err(MermaidError::Parse(format!(
            "expected numeric range `min --> max`, found `{rest}`"
        )));
    };
    let min: f64 = lhs
        .trim()
        .parse()
        .map_err(|_| MermaidError::Parse(format!("invalid axis minimum `{}`", lhs.trim())))?;
    let max: f64 = rhs
        .trim()
        .parse()
        .map_err(|_| MermaidError::Parse(format!("invalid axis maximum `{}`", rhs.trim())))?;
    if !min.is_finite() || !max.is_finite() || max <= min {
        return Err(MermaidError::Parse(format!(
            "invalid axis range `{min} --> {max}` (maximum must exceed minimum)"
        )));
    }
    Ok((min, max))
}

fn parse_x_axis(rest: &str) -> Result<(String, Option<XAxis>), MermaidError> {
    let (label, tail) = extract_leading_label(rest);
    if tail.is_empty() {
        return Ok((label, None));
    }
    if tail.starts_with('[') {
        let Some(inner) = tail.strip_prefix('[').and_then(|s| s.strip_suffix(']')) else {
            return Err(MermaidError::Parse(format!(
                "unclosed x-axis category list `{tail}`"
            )));
        };
        let categories: Vec<String> = inner
            .split(',')
            .map(clean_label)
            .filter(|c| !c.is_empty())
            .collect();
        if categories.is_empty() {
            return Err(MermaidError::Parse("empty x-axis category list".into()));
        }
        return Ok((label, Some(XAxis::Categories(categories))));
    }
    if tail.contains("-->") {
        let (min, max) = parse_range(tail)?;
        return Ok((label, Some(XAxis::Numeric { min, max })));
    }
    Ok((clean_label(rest), None))
}

fn parse_y_axis(rest: &str) -> Result<(String, Option<(f64, f64)>), MermaidError> {
    let (label, tail) = extract_leading_label(rest);
    if tail.is_empty() {
        return Ok((label, None));
    }
    if tail.contains("-->") {
        let range = parse_range(tail)?;
        return Ok((label, Some(range)));
    }
    Ok((clean_label(rest), None))
}

fn parse_number_list(rest: &str) -> Result<Vec<f64>, MermaidError> {
    let trimmed = rest.trim();
    let Some(inner) = trimmed.strip_prefix('[').and_then(|s| s.strip_suffix(']')) else {
        return Err(MermaidError::Parse(format!(
            "expected bracketed numeric list `[a, b, ...]`, found `{trimmed}`"
        )));
    };
    let mut out = Vec::new();
    for item in inner.split(',') {
        let t = item.trim();
        if t.is_empty() {
            continue;
        }
        let val: f64 = t
            .parse()
            .map_err(|_| MermaidError::Parse(format!("invalid numeric value `{t}` in xychart")))?;
        if !val.is_finite() {
            return Err(MermaidError::Parse(format!(
                "non-finite numeric value `{t}` in xychart"
            )));
        }
        out.push(val);
    }
    if out.is_empty() {
        return Err(MermaidError::Parse("empty numeric list in xychart".into()));
    }
    Ok(out)
}

fn draw_xychart(
    title: &str,
    x_label: &str,
    y_label: &str,
    x_axis: &XAxis,
    y_range: Option<(f64, f64)>,
    series: &[Series],
    theme: Option<MermaidTheme>,
) -> String {
    let (y_min, y_max) = match y_range {
        Some(r) => r,
        None => {
            let mut min_v = f64::INFINITY;
            let mut max_v = f64::NEG_INFINITY;
            for s in series {
                for &v in &s.values {
                    min_v = min_v.min(v);
                    max_v = max_v.max(v);
                }
            }
            let lo = min_v.min(0.0);
            let hi = if (max_v - lo).abs() < 1e-9 {
                lo + 10.0
            } else {
                max_v * 1.1
            };
            (lo, hi)
        }
    };
    let y_span = (y_max - y_min).max(1e-9);

    let count = match x_axis {
        XAxis::Categories(cats) => cats.len().max(1),
        XAxis::Numeric { .. } => series.iter().map(|s| s.values.len()).max().unwrap_or(1),
    };

    let mut top_pad = if title.is_empty() { 24.0 } else { 44.0 };
    if !y_label.is_empty() {
        top_pad += 18.0;
    }
    let left_pad = 58.0;
    let right_pad = 28.0;
    let bottom_pad = if x_label.is_empty() { 44.0 } else { 64.0 };

    let slot_w = (460.0 / (count as f64)).clamp(36.0, 96.0);
    let plot_w = (slot_w * (count as f64)).max(280.0);
    let plot_h = 220.0;
    let total_w = (left_pad + plot_w + right_pad).max(if title.is_empty() {
        0.0
    } else {
        estimate_text_width(title, 14.0) + 48.0
    });
    let total_h = top_pad + plot_h + bottom_pad;

    let aria = if title.is_empty() {
        format!("XY chart with {} series", series.len())
    } else {
        format!("XY chart: {title}")
    };
    let mut svg = SvgBuilder::with_theme(total_w, total_h, aria, theme);

    if !title.is_empty() {
        svg.text(
            total_w / 2.0,
            22.0,
            title,
            "middle",
            "md-label md-label-bold",
        );
    }

    // Plot area background
    svg.rect(left_pad, top_pad, plot_w, plot_h, 4.0, "md-xy-bg");

    // Horizontal gridlines and Y-axis tick labels
    let y_ticks = 4usize;
    for i in 0..=y_ticks {
        let frac = (i as f64) / (y_ticks as f64);
        let y = top_pad + plot_h - frac * plot_h;
        let val = y_min + frac * y_span;
        if i > 0 {
            svg.line(left_pad, y, left_pad + plot_w, y, "md-xy-grid");
        }
        svg.text(left_pad - 8.0, y, &fmt_num(val), "end", "md-edge-label");
    }

    // Axes
    svg.line(left_pad, top_pad, left_pad, top_pad + plot_h, "md-xy-axis");
    svg.line(
        left_pad,
        top_pad + plot_h,
        left_pad + plot_w,
        top_pad + plot_h,
        "md-xy-axis",
    );

    if !y_label.is_empty() {
        svg.text(
            left_pad,
            top_pad - 14.0,
            y_label,
            "start",
            "md-subgraph-title",
        );
    }
    if !x_label.is_empty() {
        svg.text(
            left_pad + plot_w / 2.0,
            total_h - 14.0,
            x_label,
            "middle",
            "md-subgraph-title",
        );
    }

    // X-axis tick labels
    let step_x = plot_w / (count as f64);
    match x_axis {
        XAxis::Categories(cats) => {
            for (idx, cat) in cats.iter().enumerate() {
                let cx = left_pad + (idx as f64 + 0.5) * step_x;
                svg.text(cx, top_pad + plot_h + 18.0, cat, "middle", "md-edge-label");
            }
        }
        XAxis::Numeric { min, max } => {
            let ticks = count.clamp(2, 6);
            for i in 0..ticks {
                let frac = (i as f64) / ((ticks - 1) as f64);
                let cx = left_pad + frac * plot_w;
                let val = min + frac * (max - min);
                svg.text(
                    cx,
                    top_pad + plot_h + 18.0,
                    &fmt_num(val),
                    "middle",
                    "md-edge-label",
                );
            }
        }
    }

    let y_to_px = |v: f64| -> f64 {
        let clamped = ((v - y_min) / y_span).clamp(0.0, 1.0);
        top_pad + plot_h - clamped * plot_h
    };
    let baseline_y = y_to_px(0.0_f64.clamp(y_min, y_max));

    // Draw bar series first so line series render on top.
    let bar_series_count = series
        .iter()
        .filter(|s| matches!(s.kind, SeriesKind::Bar))
        .count();
    let mut bar_series_idx = 0usize;
    for s in series {
        if !matches!(s.kind, SeriesKind::Bar) {
            continue;
        }
        let group_w = (step_x * 0.68).max(8.0);
        let single_w = (group_w / (bar_series_count.max(1) as f64)).max(6.0);
        let offset = (bar_series_idx as f64) * single_w - group_w / 2.0;
        let bar_class = if bar_series_idx.is_multiple_of(2) {
            "md-xy-bar"
        } else {
            "md-gantt-done"
        };
        for (idx, &v) in s.values.iter().enumerate() {
            let cx = left_pad + (idx as f64 + 0.5) * step_x;
            let vy = y_to_px(v);
            let rect_y = vy.min(baseline_y);
            let rect_h = (baseline_y - vy).abs().max(2.0);
            svg.rect(cx + offset, rect_y, single_w - 2.0, rect_h, 3.0, bar_class);
        }
        bar_series_idx += 1;
    }

    // Draw line series on top.
    for s in series {
        if !matches!(s.kind, SeriesKind::Line) {
            continue;
        }
        let mut path = String::new();
        let mut points = Vec::with_capacity(s.values.len());
        for (idx, &v) in s.values.iter().enumerate() {
            let cx = left_pad + (idx as f64 + 0.5) * step_x;
            let cy = y_to_px(v);
            points.push((cx, cy));
            if idx == 0 {
                let _ = write!(path, "M {} {}", fmt_num(cx), fmt_num(cy));
            } else {
                let _ = write!(path, " L {} {}", fmt_num(cx), fmt_num(cy));
            }
        }
        if points.len() >= 2 {
            svg.path(&path, "md-xy-line");
        }
        for (cx, cy) in points {
            svg.circle(cx, cy, 4.0, "md-xy-point");
        }
    }

    svg.finish()
}
