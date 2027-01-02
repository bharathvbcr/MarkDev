//! Automated WCAG 2.2 AA contrast and media-scoping tests for MarkDev HTML,
//! static site, print, high-contrast, forced-colors, and standalone Mermaid SVG
//! exports.

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;

use markdev_html::site::{export_site, render_site_preview_page, SiteExportOptions};
use markdev_html::{render_document_with_options, ExportOptions, ExportTheme};

#[derive(Clone, Copy, Debug)]
struct Rgba {
    r: f64,
    g: f64,
    b: f64,
    a: f64,
}

fn parse_hex(raw: &str) -> Rgba {
    let hex = raw.trim().trim_start_matches('#');
    match hex.len() {
        3 => {
            let r = u8::from_str_radix(&hex[0..1], 16).expect("valid hex") * 17;
            let g = u8::from_str_radix(&hex[1..2], 16).expect("valid hex") * 17;
            let b = u8::from_str_radix(&hex[2..3], 16).expect("valid hex") * 17;
            Rgba {
                r: f64::from(r),
                g: f64::from(g),
                b: f64::from(b),
                a: 1.0,
            }
        }
        6 => {
            let r = u8::from_str_radix(&hex[0..2], 16).expect("valid hex");
            let g = u8::from_str_radix(&hex[2..4], 16).expect("valid hex");
            let b = u8::from_str_radix(&hex[4..6], 16).expect("valid hex");
            Rgba {
                r: f64::from(r),
                g: f64::from(g),
                b: f64::from(b),
                a: 1.0,
            }
        }
        8 => {
            let r = u8::from_str_radix(&hex[0..2], 16).expect("valid hex");
            let g = u8::from_str_radix(&hex[2..4], 16).expect("valid hex");
            let b = u8::from_str_radix(&hex[4..6], 16).expect("valid hex");
            let a = u8::from_str_radix(&hex[6..8], 16).expect("valid hex");
            Rgba {
                r: f64::from(r),
                g: f64::from(g),
                b: f64::from(b),
                a: f64::from(a) / 255.0,
            }
        }
        _ => panic!("unsupported hex color `{raw}`"),
    }
}

fn composite_over(fg: Rgba, bg: Rgba) -> Rgba {
    let a = fg.a;
    Rgba {
        r: fg.r * a + bg.r * (1.0 - a),
        g: fg.g * a + bg.g * (1.0 - a),
        b: fg.b * a + bg.b * (1.0 - a),
        a: 1.0,
    }
}

/// Evaluates `color-mix(in srgb, fg pct%, other)` (or `transparent` over `bg`).
fn color_mix_srgb(fg: Rgba, pct: f64, bg: Rgba) -> Rgba {
    let w = pct / 100.0;
    Rgba {
        r: fg.r * w + bg.r * (1.0 - w),
        g: fg.g * w + bg.g * (1.0 - w),
        b: fg.b * w + bg.b * (1.0 - w),
        a: 1.0,
    }
}

fn relative_luminance(c: Rgba) -> f64 {
    fn channel(v: f64) -> f64 {
        let s = v / 255.0;
        if s <= 0.04045 {
            s / 12.92
        } else {
            ((s + 0.055) / 1.055).powf(2.4)
        }
    }
    0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
}

fn contrast_ratio(a: Rgba, b: Rgba) -> f64 {
    let la = relative_luminance(a);
    let lb = relative_luminance(b);
    let (hi, lo) = if la >= lb { (la, lb) } else { (lb, la) };
    (hi + 0.05) / (lo + 0.05)
}

/// Extracts the body of the first balanced `{ ... }` block starting at `prefix`.
fn extract_block<'a>(css: &'a str, prefix: &str) -> &'a str {
    let start = css
        .find(prefix)
        .unwrap_or_else(|| panic!("missing CSS block `{prefix}`"));
    let open = css[start..]
        .find('{')
        .map(|i| start + i)
        .expect("block must have opening brace");
    let mut depth = 0usize;
    for (offset, ch) in css[open..].char_indices() {
        match ch {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 {
                    return &css[open + 1..open + offset];
                }
            }
            _ => {}
        }
    }
    panic!("unclosed CSS block `{prefix}`");
}

/// Parses `--name: #hex;` custom property declarations from a CSS block.
fn parse_custom_properties(block: &str) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    for decl in block.split(';') {
        let decl = decl.trim();
        let Some((name, value)) = decl.split_once(':') else {
            continue;
        };
        let name = name.trim();
        let value = value.trim();
        if name.starts_with("--") && value.starts_with('#') {
            map.insert(name.to_string(), value.to_string());
        }
    }
    map
}

fn merge_tokens(
    base: &BTreeMap<String, String>,
    overrides: &BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    let mut merged = base.clone();
    for (k, v) in overrides {
        merged.insert(k.clone(), v.clone());
    }
    merged
}

fn extract_style_blocks(html: &str) -> Vec<&str> {
    let mut blocks = Vec::new();
    let mut rest = html;
    while let Some(open) = rest.find("<style>") {
        let after = &rest[open + "<style>".len()..];
        let close = after.find("</style>").expect("unclosed <style>");
        blocks.push(&after[..close]);
        rest = &after[close + "</style>".len()..];
    }
    blocks
}

fn assert_palette_wcag_aa(mode: &str, tokens: &BTreeMap<String, String>) {
    let color = |name: &str| -> Rgba {
        let hex = tokens
            .get(name)
            .unwrap_or_else(|| panic!("{mode}: missing token `{name}`"));
        parse_hex(hex)
    };

    let bg = color("--bg");
    let subtle = color("--subtle");
    let md_canvas = color("--md-canvas");
    let md_node_bg = color("--md-node-bg");
    let md_note_bg = color("--md-note-bg");
    let md_gantt_bg = color("--md-gantt-bg");
    let text = color("--text");
    let muted = color("--muted");
    let link = color("--link");
    let border = color("--border");
    let mark_bg = composite_over(color("--mark"), bg);

    let text_pairs: Vec<(&str, Rgba, Rgba)> = vec![
        ("--text on --bg", text, bg),
        ("--text on --subtle", text, subtle),
        ("--text on --md-canvas", text, md_canvas),
        ("--text on --md-node-bg", text, md_node_bg),
        ("--text on --md-note-bg", text, md_note_bg),
        ("--text on --mark", text, mark_bg),
        ("--muted on --bg", muted, bg),
        ("--muted on --subtle", muted, subtle),
        ("--muted on --md-canvas", muted, md_canvas),
        ("--muted on --md-node-bg", muted, md_node_bg),
        ("--link on --bg", link, bg),
        ("--link on --subtle", link, subtle),
        (
            ".tag (--link on 12% tint over --bg)",
            link,
            color_mix_srgb(link, 12.0, bg),
        ),
        (
            ".site-nav-link.active (--link on 12% tint over --subtle)",
            link,
            color_mix_srgb(link, 12.0, subtle),
        ),
        ("--accent on --bg", color("--accent"), bg),
        (
            ".md-er-key (--md-node-stroke on --md-node-bg)",
            color("--md-node-stroke"),
            md_node_bg,
        ),
        (
            ".md-er-key-accent (--md-accent-stroke on --md-node-bg)",
            color("--md-accent-stroke"),
            md_node_bg,
        ),
        (
            ".mermaid-error (--caution on 6% caution over --subtle)",
            color("--caution"),
            color_mix_srgb(color("--caution"), 6.0, subtle),
        ),
    ];

    for (label, fg, surface) in text_pairs {
        let ratio = contrast_ratio(fg, surface);
        assert!(
            ratio >= 4.5,
            "{mode}: {label} contrast {ratio:.2}:1 is below WCAG 2.2 AA 4.5:1"
        );
    }

    for callout in [
        "--note",
        "--tip",
        "--important",
        "--warning",
        "--caution",
        "--cyan",
        "--orange",
        "--gray",
    ] {
        let fg = color(callout);
        let surface = color_mix_srgb(fg, 9.0, bg);
        let ratio = contrast_ratio(fg, surface);
        assert!(
            ratio >= 4.5,
            "{mode}: callout {callout} over 9% tint contrast {ratio:.2}:1 is below 4.5:1"
        );
    }

    for hl in [
        "--hl-keyword",
        "--hl-string",
        "--hl-number",
        "--hl-comment",
        "--hl-function",
        "--hl-type",
        "--hl-constant",
        "--hl-variable",
        "--hl-operator",
        "--hl-punctuation",
        "--hl-attribute",
    ] {
        let fg = color(hl);
        let ratio = contrast_ratio(fg, subtle);
        assert!(
            ratio >= 4.5,
            "{mode}: syntax token {hl} on --subtle contrast {ratio:.2}:1 is below 4.5:1"
        );
    }

    let non_text_pairs: Vec<(&str, Rgba, Rgba)> = vec![
        ("--border on --bg", border, bg),
        ("--border on --subtle", border, subtle),
        ("--border on --md-canvas", border, md_canvas),
        ("--border on --md-node-bg", border, md_node_bg),
        ("--border on --md-gantt-bg", border, md_gantt_bg),
        (
            "--md-muted-stroke on --md-canvas",
            color("--md-muted-stroke"),
            md_canvas,
        ),
        (
            "--md-muted-stroke on --md-node-bg",
            color("--md-muted-stroke"),
            md_node_bg,
        ),
        (
            "--md-node-stroke on --md-canvas",
            color("--md-node-stroke"),
            md_canvas,
        ),
        (
            "--md-accent-stroke on --md-canvas",
            color("--md-accent-stroke"),
            md_canvas,
        ),
        ("--md-edge on --md-canvas", color("--md-edge"), md_canvas),
        (
            "--md-edge-accent on --md-canvas",
            color("--md-edge-accent"),
            md_canvas,
        ),
    ];

    for (label, stroke, surface) in non_text_pairs {
        let ratio = contrast_ratio(stroke, surface);
        assert!(
            ratio >= 3.0,
            "{mode}: {label} contrast {ratio:.2}:1 is below WCAG 2.2 AA 3.0:1"
        );
    }
}

#[test]
fn document_css_palettes_meet_wcag_aa_across_light_dark_high_contrast_and_print() {
    let html = render_document_with_options(
        "# Contrast Audit\n\n[Link](https://example.com) #tag",
        "Audit",
        &ExportOptions {
            theme: ExportTheme::Auto,
            ..Default::default()
        },
    )
    .expect("auto render");

    // Guardrail: single-file HTML remains script-free with strict CSP.
    assert!(!html.to_ascii_lowercase().contains("<script"));
    assert!(html.contains("default-src 'none'"));

    let styles = extract_style_blocks(&html);
    assert_eq!(styles.len(), 1, "Auto theme should emit one <style> block");
    let css = styles[0];

    // Requirement 1: dark mode media query is gated to screen media.
    assert!(
        css.contains("@media screen and (prefers-color-scheme: dark)"),
        "dark mode must be gated to @media screen and (prefers-color-scheme: dark)"
    );
    assert!(
        !css.contains("@media (prefers-color-scheme: dark)"),
        "unscoped @media (prefers-color-scheme: dark) must not exist"
    );

    // Requirement 6: links are underlined by default.
    assert!(
        !css.contains("a:not(:hover) { text-decoration: none; }"),
        "links must not have default underlines stripped"
    );

    // Requirement 7: prefers-contrast and forced-colors rules exist.
    assert!(css.contains("@media (prefers-contrast: more)"));
    assert!(css.contains("@media (forced-colors: active)"));

    let light_tokens = parse_custom_properties(extract_block(css, ":root {"));
    let dark_block = extract_block(css, "@media screen and (prefers-color-scheme: dark)");
    let dark_overrides = parse_custom_properties(extract_block(dark_block, ":root {"));
    let dark_tokens = merge_tokens(&light_tokens, &dark_overrides);

    let hc_light_block = extract_block(css, "@media (prefers-contrast: more)");
    let hc_light_overrides = parse_custom_properties(extract_block(hc_light_block, ":root {"));
    let hc_light_tokens = merge_tokens(&light_tokens, &hc_light_overrides);

    let hc_dark_block = extract_block(
        css,
        "@media screen and (prefers-color-scheme: dark) and (prefers-contrast: more)",
    );
    let hc_dark_overrides = parse_custom_properties(extract_block(hc_dark_block, ":root {"));
    let hc_dark_tokens = merge_tokens(&dark_tokens, &hc_dark_overrides);

    let print_block = extract_block(css, "@media print");
    let print_overrides = parse_custom_properties(extract_block(print_block, ":root {"));

    // Requirement 2: @media print must explicitly reset every token defined in dark mode
    // so dark OS preferences never leak onto white paper.
    for key in dark_overrides.keys() {
        assert!(
            print_overrides.contains_key(key),
            "@media print must explicitly reset dark token `{key}`"
        );
    }

    assert_palette_wcag_aa("DOCUMENT_MIDDLE Light", &light_tokens);
    assert_palette_wcag_aa("DOCUMENT_MIDDLE Dark", &dark_tokens);
    assert_palette_wcag_aa("DOCUMENT_MIDDLE High-Contrast Light", &hc_light_tokens);
    assert_palette_wcag_aa("DOCUMENT_MIDDLE High-Contrast Dark", &hc_dark_tokens);
    assert_palette_wcag_aa("DOCUMENT_MIDDLE Print", &print_overrides);
}

#[test]
fn explicit_light_and_dark_themes_are_screen_scoped_and_match_document_tokens() {
    let auto_html = render_document_with_options(
        "# Auto",
        "Auto",
        &ExportOptions {
            theme: ExportTheme::Auto,
            ..Default::default()
        },
    )
    .expect("auto render");
    let base_css = extract_style_blocks(&auto_html)[0];
    let base_light = parse_custom_properties(extract_block(base_css, ":root {"));
    let base_dark = merge_tokens(
        &base_light,
        &parse_custom_properties(extract_block(
            extract_block(base_css, "@media screen and (prefers-color-scheme: dark)"),
            ":root {",
        )),
    );

    let light_html = render_document_with_options(
        "# Light",
        "Light",
        &ExportOptions {
            theme: ExportTheme::Light,
            ..Default::default()
        },
    )
    .expect("light render");
    let light_extra = extract_style_blocks(&light_html)[1];
    assert!(
        light_extra.contains("@media screen { :root { color-scheme: light;"),
        "ExportTheme::Light must be scoped to @media screen so it cannot override @media print"
    );
    let explicit_light = parse_custom_properties(extract_block(
        extract_block(light_extra, "@media screen"),
        ":root {",
    ));
    assert_eq!(
        explicit_light, base_light,
        "ExportTheme::Light tokens drifted from DOCUMENT_MIDDLE :root"
    );
    assert_palette_wcag_aa("ExportTheme::Light", &explicit_light);

    let dark_html = render_document_with_options(
        "# Dark",
        "Dark",
        &ExportOptions {
            theme: ExportTheme::Dark,
            ..Default::default()
        },
    )
    .expect("dark render");
    let dark_extra = extract_style_blocks(&dark_html)[1];
    assert!(
        dark_extra.contains("@media screen { :root { color-scheme: dark;"),
        "ExportTheme::Dark must be scoped to @media screen"
    );
    let explicit_dark = parse_custom_properties(extract_block(
        extract_block(dark_extra, "@media screen"),
        ":root {",
    ));
    assert_eq!(
        explicit_dark, base_dark,
        "ExportTheme::Dark tokens drifted from DOCUMENT_MIDDLE dark :root"
    );
    assert_palette_wcag_aa("ExportTheme::Dark", &explicit_dark);
}

#[test]
fn site_chrome_css_has_high_contrast_forced_colors_and_screen_scoped_light_theme() {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let root: PathBuf = std::env::temp_dir().join(format!(
        "markdev-site-contrast-{}-{stamp}",
        std::process::id()
    ));
    fs::create_dir_all(&root).unwrap();
    fs::write(
        root.join("index.md"),
        "# Site Preview\n\nBody text with [link](https://example.com) and #tag.\n",
    )
    .unwrap();

    let preview = render_site_preview_page(
        &root,
        None,
        &SiteExportOptions {
            theme: ExportTheme::Light,
            ..Default::default()
        },
    )
    .expect("site preview");

    let styles = extract_style_blocks(&preview);
    assert_eq!(
        styles.len(),
        2,
        "site page emits base + chrome style blocks"
    );
    let chrome_css = styles[1];

    assert!(
        chrome_css.contains(".site-search input::placeholder { color: var(--muted); opacity: 1; }"),
        "SITE_CHROME_CSS must style .site-search input::placeholder with color: var(--muted) and opacity: 1"
    );
    assert!(
        chrome_css.contains("@media (prefers-contrast: more)"),
        "SITE_CHROME_CSS must include @media (prefers-contrast: more)"
    );
    assert!(
        chrome_css.contains("@media (forced-colors: active)"),
        "SITE_CHROME_CSS must include @media (forced-colors: active)"
    );
    assert!(
        chrome_css.contains("@media screen { :root { color-scheme: light;"),
        "static site ExportTheme::Light override must be scoped to @media screen"
    );

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn svg_wrapper_page_uses_explicit_contrast_safe_viewer_surface() {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let root: PathBuf = std::env::temp_dir().join(format!(
        "markdev-svg-contrast-{}-{stamp}",
        std::process::id()
    ));
    let vault = root.join("vault");
    let out = root.join("out");
    fs::create_dir_all(&vault).unwrap();

    fs::write(
        vault.join("index.md"),
        "# Home\n\n[Open diagram](diagram.svg)\n",
    )
    .unwrap();
    fs::write(
        vault.join("diagram.svg"),
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="40"><text x="10" y="25" fill="#111111">Diagram</text></svg>"##,
    )
    .unwrap();

    export_site(&vault, &out, &SiteExportOptions::default()).expect("site export");
    let wrapper_html = fs::read_to_string(out.join("diagram.svg.html"))
        .expect("svg wrapper page should be emitted");

    assert!(
        wrapper_html.contains("<figure class=\"svg-viewer\"><img src=\"data:image/svg+xml;base64,"),
        "render_svg_wrapper_page must wrap SVG img in .svg-viewer"
    );
    assert!(
        wrapper_html.contains(".svg-viewer { display: flex; justify-content: center; padding: 1.25rem; border: 1px solid var(--border); border-radius: 10px; background: #ffffff; }"),
        "DOCUMENT_MIDDLE must style .svg-viewer with an explicit light surface background"
    );

    let _ = fs::remove_dir_all(&root);
}

#[cfg(feature = "mermaid")]
#[test]
fn standalone_mermaid_svg_palettes_meet_wcag_aa_without_style_tags() {
    use markdev_html::mermaid::svg::apply_standalone_theme;
    use markdev_html::mermaid::MermaidAppearance;

    let sample_svg = concat!(
        r#"<svg xmlns="http://www.w3.org/2000/svg" width="320" height="200">"#,
        r#"<rect class="md-node" x="10" y="10" width="80" height="30" />"#,
        r#"<rect class="md-node md-node-accent" x="10" y="50" width="80" height="30" />"#,
        r#"<rect class="md-node md-node-muted" x="10" y="90" width="80" height="30" />"#,
        r#"<line class="md-node-divider" x1="10" y1="20" x2="90" y2="20" />"#,
        r#"<rect class="md-subgraph" x="0" y="0" width="100" height="100" />"#,
        r#"<text class="md-label" x="20" y="30">Node</text>"#,
        r#"<text class="md-label md-label-muted" x="20" y="45">Muted</text>"#,
        r#"<path class="md-edge" d="M 0 0 L 10 10" />"#,
        r#"<path class="md-edge md-edge-accent" d="M 0 0 L 10 10" />"#,
        r#"<rect class="md-note-box" x="110" y="10" width="80" height="30" />"#,
        r#"<text class="md-er-key" x="120" y="30">PK</text>"#,
        r#"<text class="md-er-key md-er-key-accent" x="120" y="50">FK</text>"#,
        r#"<rect class="md-gantt-bg" x="110" y="60" width="80" height="30" />"#,
        r#"</svg>"#,
    );

    fn attr_for_class<'a>(svg: &'a str, class_exact: &str, attr: &str) -> &'a str {
        let needle = format!(r#"class="{class_exact}""#);
        let pos = svg
            .find(&needle)
            .unwrap_or_else(|| panic!("missing element with `{needle}`"));
        let end = svg[pos..].find('>').expect("closing tag") + pos;
        let tag = &svg[pos..=end];
        let attr_needle = format!(r#"{attr}=""#);
        let attr_pos = tag
            .find(&attr_needle)
            .unwrap_or_else(|| panic!("missing `{attr}` on `{needle}` in `{tag}`"));
        let rest = &tag[attr_pos + attr_needle.len()..];
        let close = rest.find('"').expect("closing quote");
        &rest[..close]
    }

    for appearance in MermaidAppearance::all() {
        let label = format!("Standalone SVG {appearance:?}");
        let themed = apply_standalone_theme(sample_svg, appearance);
        assert!(
            !themed.to_ascii_lowercase().contains("<style"),
            "{label}: standalone SVG must remain free of <style> tags for NSImage FFI safety"
        );

        // Background rect is inserted immediately after `<svg ...>`.
        let bg_marker = r#"<rect x="0" y="0" width="320" height="200" fill=""#;
        let bg_pos = themed.find(bg_marker).expect("canvas rect");
        let bg_rest = &themed[bg_pos + bg_marker.len()..];
        let canvas = parse_hex(&bg_rest[..bg_rest.find('"').unwrap()]);

        let node_bg = parse_hex(attr_for_class(&themed, "md-node", "fill"));
        let node_stroke = parse_hex(attr_for_class(&themed, "md-node", "stroke"));
        let accent_stroke = parse_hex(attr_for_class(&themed, "md-node md-node-accent", "stroke"));
        let muted_stroke = parse_hex(attr_for_class(&themed, "md-node md-node-muted", "stroke"));
        let border = parse_hex(attr_for_class(&themed, "md-node-divider", "stroke"));
        let subtle = parse_hex(attr_for_class(&themed, "md-subgraph", "fill"));
        let text = parse_hex(attr_for_class(&themed, "md-label", "fill"));
        let muted = parse_hex(attr_for_class(&themed, "md-label md-label-muted", "fill"));
        let edge = parse_hex(attr_for_class(&themed, "md-edge", "stroke"));
        let edge_accent = parse_hex(attr_for_class(&themed, "md-edge md-edge-accent", "stroke"));
        let note_bg = parse_hex(attr_for_class(&themed, "md-note-box", "fill"));
        let er_key = parse_hex(attr_for_class(&themed, "md-er-key", "fill"));
        let er_key_accent = parse_hex(attr_for_class(
            &themed,
            "md-er-key md-er-key-accent",
            "fill",
        ));
        let gantt_bg = parse_hex(attr_for_class(&themed, "md-gantt-bg", "fill"));

        for (pair, fg, bg) in [
            ("text on node_bg", text, node_bg),
            ("text on note_bg", text, note_bg),
            ("muted on canvas", muted, canvas),
            ("muted on node_bg", muted, node_bg),
            ("er_key on node_bg", er_key, node_bg),
            ("er_key_accent on node_bg", er_key_accent, node_bg),
        ] {
            let ratio = contrast_ratio(fg, bg);
            assert!(
                ratio >= 4.5,
                "{label}: {pair} contrast {ratio:.2}:1 is below 4.5:1"
            );
        }

        for (pair, stroke, bg) in [
            ("border on canvas", border, canvas),
            ("border on node_bg", border, node_bg),
            ("border on subtle", border, subtle),
            ("border on gantt_bg", border, gantt_bg),
            ("muted_stroke on canvas", muted_stroke, canvas),
            ("muted_stroke on node_bg", muted_stroke, node_bg),
            ("node_stroke on canvas", node_stroke, canvas),
            ("accent_stroke on canvas", accent_stroke, canvas),
            ("edge on canvas", edge, canvas),
            ("edge_accent on canvas", edge_accent, canvas),
        ] {
            let ratio = contrast_ratio(stroke, bg);
            assert!(
                ratio >= 3.0,
                "{label}: {pair} contrast {ratio:.2}:1 is below 3.0:1"
            );
        }
    }
}
