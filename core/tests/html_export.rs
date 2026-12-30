use std::path::PathBuf;

use markdev::ffi::{
    md_html_bytes, md_html_free, md_html_render, HTMLRenderOptions, DIALECT_MODE_EXPLICIT,
    FILE_ACCESS_UNRESTRICTED, SYNTAX_EXT_OBSIDIAN_VAULT,
};
use markdev::html::{
    render_document, render_document_with_options, slugify, sniff_image, ExportOptions,
    HTMLExportError, LinkBase, MAX_EMBEDDED_IMAGE_BYTES, MAX_SOURCE_BYTES, MAX_TITLE_BYTES,
};

#[test]
fn markdown_is_rendered_as_semantic_html() {
    let html = render_document(
        "# Heading\n\nA **strong** idea.\n\n- [x] done\n\n| A | B |\n|---|---|\n| 1 | 2 |",
        "Example",
    )
    .expect("ordinary markdown should export");

    assert!(html.contains("<h1 id=\"heading\">Heading<a class=\"anchor\" href=\"#heading\""));
    assert!(html.contains("<strong>strong</strong>"));
    assert!(html.contains("<input disabled=\"\" type=\"checkbox\" checked=\"\"/>"));
    assert!(html.contains("<table>"));
    assert!(!html.contains("<pre># Heading"));
}

#[test]
fn raw_html_and_title_markup_are_inert() {
    let html = render_document(
        "</pre><script>globalThis.owned = true</script><img src=x onerror=alert(1)>",
        "<img src=x onerror=alert(2)>",
    )
    .expect("hostile markdown should still export as text");

    assert!(!html.contains("<script>"));
    assert!(!html.contains("<img src=x"));
    assert!(html.contains("&lt;script&gt;"));
    assert!(html.contains("&lt;img src=x onerror=alert(2)&gt;"));
}

#[test]
fn active_link_schemes_are_replaced() {
    let html = render_document(
        "[js](JaVaScRiPt:alert(1)) [data](data:text/html,owned) [web](https://example.com)",
        "Links",
    )
    .expect("links should export");

    assert!(!html.to_ascii_lowercase().contains("javascript:"));
    assert!(!html.to_ascii_lowercase().contains("data:text/html"));
    assert!(html.contains("href=\"#\""));
    assert!(html.contains("href=\"https://example.com\""));
}

#[test]
fn exported_document_has_a_closed_content_security_policy() {
    let html = render_document("body", "Policy").expect("document should export");

    assert!(html.contains("default-src 'none'"));
    assert!(html.contains("object-src 'none'"));
    assert!(html.contains("base-uri 'none'"));
    assert!(html.contains("form-action 'none'"));
    assert!(html.contains("name=\"referrer\" content=\"no-referrer\""));
}

#[test]
fn nul_and_unicode_never_break_the_ffi_friendly_output() {
    let html = render_document("hello\0 🧪", "A\0β").expect("valid Rust text should export");

    assert!(!html.as_bytes().contains(&0));
    assert!(html.contains('🧪'));
    assert!(html.contains('β'));
}

#[test]
fn oversized_documents_are_refused_before_rendering() {
    let source = "x".repeat(MAX_SOURCE_BYTES + 1);
    assert_eq!(
        render_document(&source, "Large"),
        Err(HTMLExportError::SourceTooLarge {
            actual: MAX_SOURCE_BYTES + 1,
            maximum: MAX_SOURCE_BYTES,
        })
    );
}

#[test]
fn an_unbounded_title_cannot_expand_the_export_without_limit() {
    // File names are ordinarily tiny, but this is a public FFI boundary and
    // must not rely on one Swift caller continuing to supply a basename.
    // Eight KiB is already far beyond any supported filesystem component.
    let title = "t".repeat(MAX_TITLE_BYTES + 1);

    assert_eq!(
        render_document("body", &title),
        Err(HTMLExportError::TitleTooLarge {
            actual: MAX_TITLE_BYTES + 1,
            maximum: MAX_TITLE_BYTES,
        })
    );
}

#[test]
fn ffi_returns_length_delimited_utf8_and_rejects_invalid_input() {
    let source = "# FFI 🧪";
    let title = "Bridge";
    let handle = unsafe {
        md_html_render(
            source.as_ptr(),
            source.len(),
            title.as_ptr(),
            title.len(),
            std::ptr::null(),
        )
    };
    assert!(!handle.is_null());

    let mut count = 0;
    let bytes = unsafe { md_html_bytes(handle, &mut count) };
    assert!(!bytes.is_null());
    let output = unsafe { std::slice::from_raw_parts(bytes, count) };
    assert!(std::str::from_utf8(output)
        .unwrap()
        .contains("<h1 id=\"ffi-\">FFI 🧪<a"));
    unsafe { md_html_free(handle) };

    let invalid = [0xff_u8];
    let rejected = unsafe {
        md_html_render(
            invalid.as_ptr(),
            invalid.len(),
            std::ptr::null(),
            0,
            std::ptr::null(),
        )
    };
    assert!(rejected.is_null());
}

/// A scratch folder unique to one test, removed when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "markdev-html-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn write(&self, name: &str, bytes: &[u8]) -> PathBuf {
        let path = self.0.join(name);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(&path, bytes).unwrap();
        path
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

const PNG_1X1: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
];

fn export_with_base(source: &str, scratch: &Scratch) -> String {
    render_document_with_options(
        source,
        "Assets",
        &ExportOptions {
            asset_base: Some(&scratch.0),
            vault_root: None,
            ..Default::default()
        },
    )
    .expect("document should export")
}

#[test]
fn headings_get_unique_github_style_anchors() {
    let html = render_document(
        "# Getting Started\n\n## Setup\n\n## Setup\n\n## Setup 1\n\n## `code` & Ünïcode!\n\n## !!!",
        "Anchors",
    )
    .unwrap();

    assert!(html.contains("<h1 id=\"getting-started\">"));
    assert!(html.contains("<h2 id=\"setup\">"));
    assert!(html.contains("<h2 id=\"setup-1\">"));
    // The literal "Setup 1" must not collide with the second "Setup".
    assert!(html.contains("<h2 id=\"setup-1-1\">"));
    assert!(html.contains("<h2 id=\"code--ünïcode\">"));
    assert!(html.contains("<h2 id=\"section\">"));
    assert!(html.contains("href=\"#getting-started\""));
}

#[test]
fn heading_markup_stays_inert_inside_anchored_headings() {
    let html = render_document("# Title <script>alert(1)</script>", "Inert").unwrap();

    assert!(!html.contains("<script>"));
    assert!(html.contains("&lt;script&gt;"));
    assert!(html.contains("<h1 id=\"title-alert1\">"));
}

#[test]
fn slugify_matches_common_browser_anchor_conventions() {
    assert_eq!(slugify("Hello, World!"), "hello-world");
    assert_eq!(slugify("  Mixed_Case-Title  "), "mixed_case-title");
    assert_eq!(slugify("Straße 2026"), "straße-2026");
    assert_eq!(slugify("\"><img>"), "img");
}

#[test]
fn wikilinks_point_at_notes_and_in_page_anchors() {
    let html = render_document(
        "[[Project Plan]] [[Plan#Next Steps|next]] [[#Local Heading]] [[diagram.svg]] [[javascript:alert(1)]]",
        "Wiki",
    )
    .unwrap();

    assert!(html.contains("href=\"Project%20Plan.md\""));
    assert!(html.contains("href=\"Plan.md#next-steps\""));
    assert!(html.contains("href=\"#local-heading\""));
    assert!(html.contains("href=\"diagram.svg\""));
    assert!(!html.to_ascii_lowercase().contains("href=\"javascript"));
}

#[test]
fn local_svg_and_raster_images_are_embedded_for_browsers() {
    let scratch = Scratch::new("embed");
    scratch.write(
        "assets/diagram.svg",
        br#"<?xml version="1.0"?><!-- a comment --><svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"/>"#,
    );
    scratch.write("pixel.png", PNG_1X1);

    let html = export_with_base(
        "![Diagram](assets/diagram.svg)\n\n![Pixel](pixel.png)\n\n![Again](./pixel.png)",
        &scratch,
    );

    assert!(html.contains("src=\"data:image/svg+xml;base64,PD94bWwg"));
    assert_eq!(
        html.matches("src=\"data:image/png;base64,iVBORw0KGgo")
            .count(),
        2
    );
    assert!(!html.contains("src=\"assets/diagram.svg\""));
}

#[test]
fn embedding_identifies_images_by_content_not_by_extension() {
    let scratch = Scratch::new("sniff");
    // A PNG named .svg is embedded as what it really is.
    scratch.write("misnamed.svg", PNG_1X1);
    // A text file with an image extension is not a picture.
    scratch.write("secret.png", b"password=hunter2");
    // HTML is not SVG even when it mentions svg.
    scratch.write("page.svg", b"<html><svg></svg></html>");

    let html = export_with_base(
        "![a](misnamed.svg) ![b](secret.png) ![c](page.svg) ![d](missing.png)",
        &scratch,
    );

    assert!(html.contains("src=\"data:image/png;base64,"));
    assert!(html.contains("src=\"secret.png\""));
    assert!(!html.contains("aHVudGVyMg"));
    assert!(html.contains("src=\"page.svg\""));
    assert!(html.contains("src=\"missing.png\""));
}

#[test]
fn embedding_never_fetches_remote_images_and_respects_size_limits() {
    let scratch = Scratch::new("limits");
    let mut large = PNG_1X1.to_vec();
    large.resize(MAX_EMBEDDED_IMAGE_BYTES + 1, 0);
    scratch.write("large.png", &large);
    scratch.write("folder/pixel.png", PNG_1X1);

    let html = export_with_base(
        "![r](https://example.com/p.png) ![p](//example.com/p.png) ![l](large.png) ![d](folder/)",
        &scratch,
    );

    assert!(html.contains("src=\"#\""));
    assert!(html.contains("src=\"large.png\""));
    assert!(html.contains("src=\"folder/\""));
    assert!(!html.contains("src=\"data:image"));
}

#[test]
fn embedding_resolves_percent_encoded_absolute_and_file_url_paths() {
    let scratch = Scratch::new("paths");
    let path = scratch.write("My Pictures/pixel.png", PNG_1X1);
    let absolute = path.to_str().unwrap().replace(' ', "%20");

    let html = export_with_base(
        &format!("![a](My%20Pictures/pixel.png) ![b]({absolute}) ![c](file://{absolute})"),
        &scratch,
    );

    assert_eq!(html.matches("src=\"data:image/png;base64,").count(), 3);
}

#[test]
fn image_sniffing_covers_browser_formats() {
    assert_eq!(sniff_image(PNG_1X1), Some("image/png"));
    assert_eq!(sniff_image(&[0xFF, 0xD8, 0xFF, 0xE0]), Some("image/jpeg"));
    assert_eq!(sniff_image(b"GIF89a......"), Some("image/gif"));
    assert_eq!(sniff_image(b"RIFF\0\0\0\0WEBPVP8 "), Some("image/webp"));
    assert_eq!(
        sniff_image(b"\0\0\0\x1cftypavif\0\0\0\0"),
        Some("image/avif")
    );
    assert_eq!(
        sniff_image("\u{FEFF}<!DOCTYPE svg><svg:svg xmlns:svg=\"x\"/>".as_bytes()),
        Some("image/svg+xml")
    );
    assert_eq!(sniff_image(b"%PDF-1.7"), None);
    assert_eq!(sniff_image(b"<svgfoo/>"), None);
    assert_eq!(sniff_image(b""), None);
}

#[test]
fn exported_document_supports_dark_mode_print_and_callouts() {
    let html = render_document("> [!WARNING]\n> Careful.\n\n$$x^2$$", "Style").unwrap();

    assert!(html.contains("prefers-color-scheme: dark"));
    assert!(html.contains("@media print"));
    assert!(html.contains("<div class=\"callout\" data-callout=\"warning\""));
    assert!(html.contains("class=\"math math-display"));
    assert!(html.contains("name=\"color-scheme\""));
}

#[test]
fn ffi_with_base_embeds_images_and_empty_base_matches_plain_render() {
    let scratch = Scratch::new("ffi");
    scratch.write("pixel.png", PNG_1X1);
    let source = "![p](pixel.png)";
    let title = "Bridge";
    let base = scratch.0.to_str().unwrap();

    let render = |base: &str| unsafe {
        let opts = HTMLRenderOptions {
            base: base.as_ptr(),
            base_len: base.len(),
            vault: std::ptr::null(),
            vault_len: 0,
            output: std::ptr::null(),
            output_len: 0,
            extensions: SYNTAX_EXT_OBSIDIAN_VAULT,
            dialect_mode: DIALECT_MODE_EXPLICIT,
            file_access: FILE_ACCESS_UNRESTRICTED,
            file_urls: false,
            _reserved: 0,
        };
        let handle = md_html_render(
            source.as_ptr(),
            source.len(),
            title.as_ptr(),
            title.len(),
            &opts,
        );
        assert!(!handle.is_null());
        let mut count = 0;
        let bytes = md_html_bytes(handle, &mut count);
        let text = std::str::from_utf8(std::slice::from_raw_parts(bytes, count))
            .unwrap()
            .to_owned();
        md_html_free(handle);
        text
    };

    assert!(render(base).contains("data:image/png;base64,"));
    assert_eq!(render(""), render_document(source, title).unwrap());

    let invalid = [0xff_u8];
    let bad_opts = HTMLRenderOptions {
        base: invalid.as_ptr(),
        base_len: invalid.len(),
        vault: std::ptr::null(),
        vault_len: 0,
        output: std::ptr::null(),
        output_len: 0,
        extensions: SYNTAX_EXT_OBSIDIAN_VAULT,
        dialect_mode: DIALECT_MODE_EXPLICIT,
        file_access: FILE_ACCESS_UNRESTRICTED,
        file_urls: false,
        _reserved: 0,
    };
    let rejected = unsafe {
        md_html_render(
            source.as_ptr(),
            source.len(),
            title.as_ptr(),
            title.len(),
            &bad_opts,
        )
    };
    assert!(rejected.is_null());
}

// MARK: - Obsidian dialect

fn main_of(html: &str) -> &str {
    let start = html.find("<main>").unwrap();
    &html[start..]
}

#[test]
fn highlights_tags_and_comments_render_like_obsidian_reading_view() {
    let html = render_document(
        "A ==key== idea #project/alpha %%private note%% done.\n\n%%\nhidden block\n%%\n\n`==code== #no %%x%%`",
        "Dialect",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("<mark>key</mark>"));
    assert!(body.contains("<span class=\"tag\">#project/alpha</span>"));
    assert!(!body.contains("private note"));
    assert!(!body.contains("hidden block"));
    assert!(body.contains("<code>==code== #no %%x%%</code>"));
}

#[test]
fn obsidian_callouts_have_titles_icons_and_fold_with_details() {
    let html = render_document(
        "> [!faq]- Why **fold**?\n> Because.\n\n> [!info]\n> Plain.\n\n> [!recipe]+\n> Custom.\n\n> [!NOTE]\n> GitHub.",
        "Callouts",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains(
        "<details class=\"callout\" data-callout=\"question\" data-callout-type=\"faq\">"
    ));
    assert!(body.contains("<span class=\"callout-title-inner\">Why <strong>fold</strong>?</span>"));
    assert!(
        body.contains("<div class=\"callout\" data-callout=\"info\" data-callout-type=\"info\">")
    );
    assert!(body.contains("<span class=\"callout-title-inner\">Info</span>"));
    assert!(body.contains("data-callout-type=\"recipe\" open>"));
    assert!(body.contains("<span class=\"callout-title-inner\">Recipe</span>"));
    assert!(body.contains("data-callout=\"note\" data-callout-type=\"note\""));
    assert!(body.contains("<p>Because.</p>"));
    assert!(!body.contains("[!faq]"));
    assert!(!body.contains("<blockquote"));
    assert_eq!(body.matches("<svg class=\"callout-icon\"").count(), 4);
    assert_eq!(body.matches("</details>").count(), 2);
}

#[test]
fn callout_titles_stay_inert() {
    let html = render_document("> [!note] <img src=x onerror=alert(1)>\n> body", "T").unwrap();
    assert!(!html.contains("<img src=x"));
}

#[test]
fn inline_footnotes_become_numbered_accessible_endnotes() {
    let html = render_document("Claim^[Source, p. 4] and more^[Second].", "Notes").unwrap();
    let body = main_of(&html);
    assert_eq!(body.matches("class=\"footnote-reference\"").count(), 2);
    assert!(body.contains("href=\"#fn-markdev-inline-1\" id=\"fnref-markdev-inline-1\" role=\"doc-noteref\" aria-label=\"Footnote 1\">1</a>"));
    assert!(body.contains("href=\"#fn-markdev-inline-2\" id=\"fnref-markdev-inline-2\" role=\"doc-noteref\" aria-label=\"Footnote 2\">2</a>"));
    assert!(body.contains(
        "<section class=\"footnotes\" role=\"doc-endnotes\" aria-label=\"Footnotes\">\n<ol>"
    ));
    assert!(body.contains(
        "<li id=\"fn-markdev-inline-1\" class=\"footnote-definition\" role=\"doc-footnote\">"
    ));
    assert!(body.contains("Source, p. 4 <a href=\"#fnref-markdev-inline-1\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"Back to reference 1\">↩</a>"));
    assert!(body.contains("Second <a href=\"#fnref-markdev-inline-2\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"Back to reference 2\">↩</a>"));
    assert!(!body.contains("^["));
}

#[test]
fn standard_footnotes_emit_prefixed_ids_endnotes_and_backlinks() {
    let html = render_document(
        "# 1\n\nText[^1] and again[^1] and other[^note].\n\n[^note]: Second note.\n\n[^1]: First note.",
        "Footnotes",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("<h1 id=\"1\">"));
    assert!(body.contains(
        "href=\"#fn-1\" id=\"fnref-1\" role=\"doc-noteref\" aria-label=\"Footnote 1\">1</a>"
    ));
    assert!(body.contains(
        "href=\"#fn-1\" id=\"fnref-1-2\" role=\"doc-noteref\" aria-label=\"Footnote 1\">1</a>"
    ));
    assert!(body.contains(
        "href=\"#fn-note\" id=\"fnref-note\" role=\"doc-noteref\" aria-label=\"Footnote 2\">2</a>"
    ));
    assert!(body.contains(
        "<section class=\"footnotes\" role=\"doc-endnotes\" aria-label=\"Footnotes\">\n<ol>"
    ));
    assert!(body.contains("<li id=\"fn-1\" class=\"footnote-definition\" role=\"doc-footnote\">"));
    assert!(body.contains("href=\"#fnref-1\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"Back to reference 1.1\""));
    assert!(body.contains("href=\"#fnref-1-2\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"Back to reference 1.2\""));
    assert!(body.contains("href=\"#fnref-note\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"Back to reference 2\""));
    // Definitions appear in reference order (1 before note), not source order.
    assert!(body.find("id=\"fn-1\"").unwrap() < body.find("id=\"fn-note\"").unwrap());
}

#[test]
fn block_ids_become_anchors_and_block_links_target_them() {
    let html = render_document(
        "A key claim. ^claim-1\n\nSee [[#^claim-1]] and [[Other#^b2|there]].",
        "B",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("A key claim.<span class=\"block-id\" id=\"^claim-1\"></span>"));
    assert!(!body.contains("^claim-1</p>"));
    assert!(body.contains("href=\"#^claim-1\""));
    assert!(body.contains("href=\"Other.md#^b2\""));
}

#[test]
fn custom_task_statuses_omit_checked_and_emit_accessible_labels() {
    let html = render_document(
        "- [/] started\n- [-] dropped\n- [>] deferred\n- [<] scheduled\n- [?] question\n- [!] urgent\n- [*] star\n- [ ] open\n- [x] done",
        "Tasks",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("<input disabled=\"\" type=\"checkbox\" data-task=\"/\" aria-label=\"In progress: started\"/>\nstarted"));
    assert!(body.contains("<input disabled=\"\" type=\"checkbox\" data-task=\"-\" aria-label=\"Cancelled: dropped\"/>\ndropped"));
    assert!(body.contains("<input disabled=\"\" type=\"checkbox\" data-task=\"&gt;\" aria-label=\"Deferred: deferred\"/>\ndeferred"));
    assert!(body.contains("<input disabled=\"\" type=\"checkbox\" data-task=\"&lt;\" aria-label=\"Scheduled: scheduled\"/>\nscheduled"));
    assert!(body.contains("<input disabled=\"\" type=\"checkbox\" data-task=\"?\" aria-label=\"Question: question\"/>\nquestion"));
    assert!(body.contains("<input disabled=\"\" type=\"checkbox\" data-task=\"!\" aria-label=\"Important: urgent\"/>\nurgent"));
    assert!(body.contains("<input disabled=\"\" type=\"checkbox\" data-task=\"*\" aria-label=\"Starred: star\"/>\nstar"));
    assert!(!body.contains("[/]"));
    // Only `- [x] done` is completed and carries `checked=""`.
    assert_eq!(body.matches("checked=\"\"").count(), 1);
    // Stylesheet includes reduced-motion override, [data-task] tokens, and visible footnote underlines.
    assert!(html.contains("@media (prefers-reduced-motion: reduce)"));
    assert!(html.contains(
        ".footnote-reference a, .footnote-reference a:not(:hover) { text-decoration: underline;"
    ));
    assert!(html.contains("input[type=\"checkbox\"][data-task=\"/\"]"));
}

#[test]
fn image_sizes_and_media_embeds_follow_obsidian_syntax() {
    let html = render_document(
        "![A cat|250](cat.png) ![[pic.png|300x200]] ![[song.mp3]] ![[clip.mp4|640]] ![[Spec.pdf]]",
        "Media",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("<img src=\"cat.png\" alt=\"A cat\" width=\"250\" loading=\"lazy\" />"));
    assert!(body.contains("<img src=\"pic.png\" alt=\"\" width=\"300\" height=\"200\""));
    assert!(body.contains("<audio class=\"media-embed\" controls src=\"song.mp3\">"));
    assert!(body.contains("<video class=\"media-embed\" controls src=\"clip.mp4\" width=\"640\">"));
    assert!(body.contains("<a class=\"embed-link pdf-embed\" href=\"Spec.pdf\">Spec.pdf</a>"));
    assert!(html.contains("media-src 'self' data: file:"));
}

#[test]
fn attachments_are_found_in_vault_folders_like_obsidian() {
    let scratch = Scratch::new("vault");
    std::fs::create_dir_all(scratch.0.join(".obsidian")).unwrap();
    scratch.write("attachments/Pasted image 1.png", PNG_1X1);
    scratch.write("Deep/Down/elsewhere.png", PNG_1X1);
    let note_dir = scratch.0.join("Notes/Sub");
    std::fs::create_dir_all(&note_dir).unwrap();

    let html = render_document_with_options(
        "![[Pasted image 1.png]] ![[elsewhere.png]] ![[missing.png]]",
        "Vault",
        &ExportOptions {
            asset_base: Some(&note_dir),
            vault_root: None,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(html.matches("src=\"data:image/png;base64,").count(), 2);
    assert!(html.contains("src=\"missing.png\""));
}

#[test]
fn note_embeds_transclude_sections_blocks_and_stop_at_cycles() {
    let scratch = Scratch::new("transclude");
    scratch.write(
        "Plan.md",
        b"---\ntags: [x]\n---\n# Plan\n\nIntro text.\n\n## Goals\n\nShip it ==now==.\n\n## Later\n\nNot this.\n\nA quotable line. ^quote\n",
    );
    scratch.write("Loop.md", b"Loop start ![[Loop]]");
    let html = render_document_with_options(
        "![[Plan]]\n\n![[Plan#Goals]]\n\n![[Plan#^quote]]\n\n![[Loop]]\n\n![[Nowhere]]",
        "Embeds",
        &ExportOptions {
            asset_base: Some(&scratch.0),
            vault_root: None,
            ..Default::default()
        },
    )
    .unwrap();
    let body = main_of(&html);
    // Three sections of Plan, and Loop once: its embed of itself is a link.
    assert_eq!(body.matches("<div class=\"markdown-embed\">").count(), 4);
    assert!(!body.contains("tags: [x]"), "frontmatter is not shown");
    assert!(body.contains("<mark>now</mark>"));
    let goals = body.split("href=\"Plan.md#goals\"").nth(1).unwrap();
    let goals = &goals[..goals.find("</div></div>").unwrap()];
    assert!(goals.contains("Ship it") && !goals.contains("Not this"));
    let quote = body.split("href=\"Plan.md#^quote\"").nth(1).unwrap();
    let quote = &quote[..quote.find("</div></div>").unwrap()];
    assert!(quote.contains("A quotable line.") && !quote.contains("Intro"));
    assert!(body.contains("<a class=\"internal-link embed-link\" href=\"Nowhere.md\">Nowhere</a>"));
    assert_eq!(body.matches("Loop start").count(), 1);
    assert!(body.contains("<a class=\"internal-link embed-link\" href=\"Loop.md\">Loop</a>"));
}

#[test]
fn wikilinks_resolve_to_notes_in_other_folders() {
    let scratch = Scratch::new("links");
    std::fs::create_dir_all(scratch.0.join(".obsidian")).unwrap();
    scratch.write("Projects/Roadmap.md", b"# Roadmap");
    let note_dir = scratch.0.join("Daily");
    std::fs::create_dir_all(&note_dir).unwrap();
    let html = render_document_with_options(
        "[[Roadmap]] [[Roadmap#Q3 Goals|goals]]",
        "Links",
        &ExportOptions {
            asset_base: Some(&note_dir),
            vault_root: None,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(html.contains("href=\"../Projects/Roadmap.md\""));
    assert!(html.contains("href=\"../Projects/Roadmap.md#q3-goals\""));
}

// MARK: - Math

#[cfg(feature = "mathml")]
#[test]
fn dollar_math_is_typeset_as_mathml() {
    let html = render_document("Euler: $e^{i\\pi}+1=0$\n\n$$\\int_0^1 x^2\\,dx$$", "Math").unwrap();
    let body = main_of(&html);
    assert!(body.contains(
        "<span class=\"math math-inline\" aria-label=\"e^{i\\pi}+1=0\" data-latex=\"e^{i\\pi}+1=0\" role=\"math\"><math display=\"inline\">"
    ));
    assert!(body.contains("<mi>π</mi>"));
    assert!(body.contains(
        "<span class=\"math math-display\" tabindex=\"0\" aria-label=\"\\int_0^1 x^2\\,dx\" data-latex=\"\\int_0^1 x^2\\,dx\" role=\"math\"><math display=\"block\">"
    ));
    assert!(body.contains("∫"));
    assert!(!body.contains("math-source"));
}

#[cfg(feature = "mathml")]
#[test]
fn editor_math_delimiters_and_math_fences_are_typeset_too() {
    let html = render_document(
        "Inline \\(x^2\\) here.\n\n\\[\n\\frac{a}{b}\n\\]\n\n```math\n\\sqrt{2}\n```",
        "Delimiters",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("<msup><mi>x</mi><mn>2</mn></msup>"));
    assert!(body.contains("<mfrac>"));
    assert!(body.contains("<msqrt>"));
    assert!(!body.contains("\\("), "delimiters are not left behind");
    assert!(
        !body.contains("<pre>"),
        "a typeset math fence is not a code block"
    );
}

#[cfg(feature = "mathml")]
#[test]
fn currency_is_prose_and_unknown_commands_fall_back_to_source() {
    let html = render_document(
        "It costs $5 and $10 today.\n\nBad $\\notacommand{x}$ here.",
        "Money",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("It costs $5 and $10 today."));
    assert!(body.contains(
        "<span class=\"math math-inline math-source\" aria-label=\"\\notacommand{x}\" data-latex=\"\\notacommand{x}\" role=\"math\">\\notacommand{x}</span>"
    ));
    assert!(!body.contains("merror"));
}

#[cfg(feature = "mathml")]
#[test]
fn typeset_math_stays_inert() {
    let html = render_document(
        "$a<b>c$ and $\\text{<script>alert(1)</script>}$ and $\\text{</math><img src=x onerror=alert(1)>}$",
        "Inert",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(!body.contains("<script"));
    assert!(!body.contains("<img"));
    assert!(body.contains("<mo>&lt;</mo>"));
    assert!(body.contains("<mo>&gt;</mo>"));
    assert_eq!(
        body.matches("<math").count(),
        body.matches("</math>").count()
    );
}

#[cfg(feature = "mathml")]
#[test]
fn math_inside_code_is_never_typeset() {
    let html = render_document("`$x^2$` and\n\n```\n\\(y\\)\n```", "Code").unwrap();
    let body = main_of(&html);
    assert!(!body.contains("<math"));
    assert!(body.contains("<code>$x^2$</code>"));
    assert!(body.contains("\\(y\\)"));
}

#[cfg(feature = "mathml")]
fn extract_embedded_style(html: &str) -> &str {
    let start = html
        .find("<style>")
        .expect("document should contain <style>")
        + "<style>".len();
    let end = start
        + html[start..]
            .find("</style>")
            .expect("document should close </style>");
    &html[start..end]
}

#[cfg(feature = "mathml")]
fn extract_mathml_classes(html: &str) -> std::collections::BTreeSet<String> {
    let mut classes = std::collections::BTreeSet::new();
    let mut rest = html;
    while let Some(math_start) = rest.find("<math") {
        let after_start = &rest[math_start..];
        let math_end = after_start
            .find("</math>")
            .expect("every <math> element should close");
        let mut snippet = &after_start[..math_end];
        while let Some(attr) = snippet.find("class=\"") {
            let after_attr = &snippet[attr + "class=\"".len()..];
            let close = after_attr
                .find('"')
                .expect("class attribute should have closing quote");
            for token in after_attr[..close].split_ascii_whitespace() {
                if !token.is_empty() {
                    classes.insert(token.to_string());
                }
            }
            snippet = &after_attr[close + 1..];
        }
        rest = &after_start[math_end + "</math>".len()..];
    }
    classes
}

#[cfg(feature = "mathml")]
fn stylesheet_defines_class_selector(css: &str, class_name: &str) -> bool {
    let needle = format!(".{class_name}");
    let mut offset = 0;
    while let Some(found) = css[offset..].find(&needle) {
        let after = offset + found + needle.len();
        let next_byte = css.as_bytes().get(after).copied();
        let is_ident_continuation =
            next_byte.is_some_and(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
        if !is_ident_continuation {
            return true;
        }
        offset = after;
    }
    false
}

#[cfg(feature = "mathml")]
#[test]
fn mathml_environment_classes_are_all_styled_in_embedded_stylesheet() {
    let corpus = r#"
$$
\begin{align}
a + b &= c \\[0.5em]
g + h &= k
\end{align}
$$

$$
\begin{align*}
x &= 1 \\
y &= 2
\end{align*}
$$

$$
f(x) = \begin{cases}
x^2 & x \ge 0 \\
-x & x < 0
\end{cases}
$$

$$
\begin{array}{:|l|c:r::}
\hline
1 & 2 & 3 \\
\hdashline
4 & 5 & 6 \\
\hline
\end{array}
$$

$$
\begin{equation}
E = mc^2
\end{equation}
$$

$$
\begin{gather}
p + q = r \\
s + t = u
\end{gather}
$$

$$
\begin{multline}
a + b + c + d + \\
e + f + g
\end{multline}
$$

$$
\begin{matrix}
1 & 2 \\
3 & 4
\end{matrix}
\quad
\begin{pmatrix*}[r]
-1 & 2 \\
3 & -4
\end{pmatrix*}
$$

$$
x \not{=} y \quad a \shortmid b \smallsmile c \nshortparallel d
$$
"#;

    let html = render_document(corpus, "MathML Conformance").unwrap();
    let body = main_of(&html);
    assert!(
        !body.contains("math-source"),
        "every formula in the MathML conformance corpus must typeset without falling back to source; body:\n{body}"
    );

    let style = extract_embedded_style(&html);
    let emitted_classes = extract_mathml_classes(body);
    assert!(
        !emitted_classes.is_empty(),
        "corpus must emit MathML environment classes"
    );

    for expected in [
        "menv-align",
        "menv-alignlike",
        "menv-with-eqn",
        "menv-nonumber",
        "menv-cases",
        "menv-cells-left",
        "menv-cells-right",
        "menv-arraylike",
        "menv-multline",
        "menv-left-solid",
        "menv-right-solid",
        "menv-left-dashed",
        "menv-right-dashed",
        "menv-hline",
        "menv-hdashline",
        "menv-border-only",
        "cell-left",
        "cell-right",
        "mop-negated",
        "small",
    ] {
        assert!(
            emitted_classes.contains(expected),
            "conformance corpus did not emit expected MathML class `{expected}`; emitted: {emitted_classes:?}"
        );
    }

    let missing: Vec<&str> = emitted_classes
        .iter()
        .map(String::as_str)
        .filter(|cls| !stylesheet_defines_class_selector(style, cls))
        .collect();
    assert!(
        missing.is_empty(),
        "emitted MathML classes lack stylesheet rules: {missing:?}"
    );

    assert!(
        !style.contains("@namespace"),
        "embedded stylesheet must not contain late @namespace declarations"
    );
    assert!(
        !style.contains("@font-face"),
        "embedded stylesheet must not contain @font-face rules"
    );
    assert!(
        !style.contains("url("),
        "embedded stylesheet must not reference external URLs"
    );
    assert!(
        !style.contains("rgba(0, 0, 0") && !style.contains("rgb(0, 0, 0"),
        "MathML negation styles must use currentColor rather than hardcoded black gradients"
    );
    assert!(
        style.contains("math .mop-negated") && style.contains("currentColor"),
        "expected theme-aware math .mop-negated rule using currentColor"
    );
    assert!(
        style.contains("counter-reset: eq-number")
            && style.contains("counter-increment: eq-number"),
        "expected eq-number counter scoping and increment rules"
    );
}

#[cfg(not(feature = "mathml"))]
#[test]
fn without_mathml_formulas_stay_as_source() {
    let html = render_document("$x^2$ and \\(y\\)", "Plain").unwrap();
    let body = main_of(&html);
    assert!(!body.contains("<math"));
    assert!(body.contains(
        "<span class=\"math math-inline math-source\" aria-label=\"x^2\" data-latex=\"x^2\" role=\"math\">x^2</span>"
    ));
    assert!(body.contains(
        "<span class=\"math math-inline math-source\" aria-label=\"y\" data-latex=\"y\" role=\"math\">y</span>"
    ));
    assert!(!html.contains("menv-align"));
    assert!(!html.contains("mop-negated"));
    assert!(!html.contains("eq-number"));
}

// MARK: - Link bases

#[test]
fn links_point_from_where_the_page_is_saved() {
    let scratch = Scratch::new("linkbase");
    std::fs::create_dir_all(scratch.0.join(".obsidian")).unwrap();
    scratch.write("Notes/Other.md", b"# Other");
    scratch.write("Notes/media/clip.mp4", b"not really video");
    let notes = scratch.0.join("Notes");
    let out = scratch.0.join("Exports/2026");
    std::fs::create_dir_all(&out).unwrap();
    let source = "[[Other]] [md](Other.md#top) ![[clip.mp4]] [web](https://example.com) [here](#x)";

    let html = render_document_with_options(
        source,
        "L",
        &ExportOptions {
            asset_base: Some(&notes),
            link_base: LinkBase::Directory(&out),
            ..Default::default()
        },
    )
    .unwrap();
    assert!(html.contains("href=\"../../Notes/Other.md\""), "wikilink");
    assert!(
        html.contains("href=\"../../Notes/Other.md#top\""),
        "markdown link"
    );
    assert!(html.contains("src=\"../../Notes/media/clip.mp4\""), "media");
    assert!(html.contains("href=\"https://example.com\""));
    assert!(html.contains("href=\"#x\""));
}

#[test]
fn browser_previews_use_absolute_file_urls() {
    let scratch = Scratch::new("fileurl");
    scratch.write("My Notes/Other.md", b"# Other");
    let notes = scratch.0.join("My Notes");
    let html = render_document_with_options(
        "[[Other]] [x](Missing%20File.md)",
        "P",
        &ExportOptions {
            asset_base: Some(&notes),
            link_base: LinkBase::FileUrl,
            ..Default::default()
        },
    )
    .unwrap();
    let expected = format!(
        "href=\"file://{}/My%20Notes/Other.md\"",
        scratch.0.to_str().unwrap()
    );
    assert!(html.contains(&expected), "{html}");
    assert!(html.contains("/My%20Notes/Missing%20File.md\""));
}

#[test]
fn links_inside_transcluded_notes_point_from_the_page() {
    let scratch = Scratch::new("translinks");
    scratch.write("Sub/Embedded.md", b"See [[Sibling]] and ![[pic.mp3]].");
    scratch.write("Sub/Sibling.md", b"# Sibling");
    let html = render_document_with_options(
        "![[Sub/Embedded]]",
        "T",
        &ExportOptions {
            asset_base: Some(&scratch.0),
            ..Default::default()
        },
    )
    .unwrap();
    assert!(html.contains("href=\"Sub/Sibling.md\""), "{html}");
    assert!(html.contains("src=\"Sub/pic.mp3\""));
}

#[test]
fn highlights_wrap_formatting_links_and_match_the_editor() {
    let html = render_document(
        "A ==**bold**== and ==[[Note]]== and ==a *b* c==, not **x ==y** z== or `==code==`.\n\n> [!note] A ==titled== callout\n> body",
        "Marks",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("<mark><strong>bold</strong></mark>"));
    assert!(body.contains("<mark><a href=\"Note.md\">Note</a></mark>"));
    assert!(body.contains("<mark>a <em>b</em> c</mark>"));
    assert!(body.contains("<strong>x ==y</strong> z=="));
    assert!(body.contains("<code>==code==</code>"));
    assert!(body.contains("A <mark>titled</mark> callout"));
    assert_eq!(
        body.matches("<mark>").count(),
        body.matches("</mark>").count()
    );
}

#[test]
fn nested_callouts_render_inside_their_parent() {
    let html = render_document(
        "> [!note] Outer\n> text\n> > [!warning] Inner\n> > deep",
        "Nested",
    )
    .unwrap();
    let body = main_of(&html);
    let outer = body.find("data-callout=\"note\"").unwrap();
    let inner = body.find("data-callout=\"warning\"").unwrap();
    assert!(outer < inner);
    assert!(body.contains("<span class=\"callout-title-inner\">Inner</span>"));
    assert!(!body.contains("[!warning]"));
    assert!(!body.contains("<blockquote"));
}

#[test]
fn nested_heading_links_and_embeds_target_the_inner_heading() {
    let scratch = Scratch::new("nested-headings");
    scratch.write(
        "Guide.md",
        b"# Guide\n\n## Setup\n\n### macOS\n\nSetup text.\n\n## Usage\n\n### macOS\n\nUsage text.\n",
    );
    let html = render_document_with_options(
        "[[Guide#Usage#macOS|mac]]\n\n![[Guide#Usage#macOS]]",
        "N",
        &ExportOptions {
            asset_base: Some(&scratch.0),
            ..Default::default()
        },
    )
    .unwrap();
    assert!(html.contains("href=\"Guide.md#macos\""));
    let embed = main_of(&html)
        .split("markdown-embed-content")
        .nth(1)
        .unwrap();
    assert!(embed.contains("Usage text.") && !embed.contains("Setup text."));
}

#[test]
fn obsidians_attachment_folder_setting_is_honoured() {
    for (setting, stored) in [
        ("Files/Images", "Files/Images/shot.png"),
        ("./assets-here", "Notes/assets-here/shot.png"),
        ("/", "shot.png"),
    ] {
        let scratch = Scratch::new("attachment-setting");
        scratch.write(
            ".obsidian/app.json",
            format!("{{\"attachmentFolderPath\": \"{setting}\"}}").as_bytes(),
        );
        scratch.write(stored, PNG_1X1);
        // A same-named decoy on a shorter path, which the by-name search
        // alone would prefer.
        if setting != "/" {
            scratch.write("Other/shot.png", b"GIF89a\x01\x00\x01\x00\x00\x00\x00;");
        }
        let notes = scratch.0.join("Notes");
        std::fs::create_dir_all(&notes).unwrap();
        let html = render_document_with_options(
            "![[shot.png]]",
            "A",
            &ExportOptions {
                asset_base: Some(&notes),
                vault_root: Some(&scratch.0),
                ..Default::default()
            },
        )
        .unwrap();
        assert!(html.contains("src=\"data:image/png;base64,"), "{setting}");
    }
}

#[test]
fn embedded_local_svgs_are_sanitized_before_base64_encoding() {
    let scratch = Scratch::new("svg-sanitize-embed");
    scratch.write(
        "assets/hostile.svg",
        br##"<?xml version="1.0"?>
<!DOCTYPE svg [<!ENTITY x "boom">]>
<?xml-stylesheet href="https://evil.invalid/x.css"?>
<svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" onload="alert(1)">
  <script>alert('xss')</script>
  <foreignObject><body><script>pwn()</script></body></foreignObject>
  <rect width="12" height="12" fill="#123456" onclick="evil()" style="fill:url(https://evil.invalid/a)"/>
</svg>"##,
    );

    let html = export_with_base("![Hostile](assets/hostile.svg)", &scratch);
    let prefix = "src=\"data:image/svg+xml;base64,";
    let start = html.find(prefix).expect("SVG should be embedded") + prefix.len();
    let end = html[start..].find('"').unwrap() + start;
    let b64 = &html[start..end];

    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut decoded = Vec::new();
    let mut buf: u32 = 0;
    let mut bits: u32 = 0;
    for b in b64.bytes() {
        if b == b'=' {
            break;
        }
        let val = TABLE.iter().position(|&c| c == b).expect("valid base64") as u32;
        buf = (buf << 6) | val;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            decoded.push(((buf >> bits) & 0xFF) as u8);
        }
    }
    let svg_text = String::from_utf8(decoded).unwrap();
    assert!(!svg_text.contains("<script"));
    assert!(!svg_text.contains("foreignObject"));
    assert!(!svg_text.contains("onload"));
    assert!(!svg_text.contains("onclick"));
    assert!(!svg_text.contains("DOCTYPE"));
    assert!(!svg_text.contains("xml-stylesheet"));
    assert!(!svg_text.contains("evil.invalid"));
    assert!(svg_text.contains("<rect width=\"12\" height=\"12\" fill=\"#123456\"/>"));
}

#[cfg(feature = "mermaid")]
#[test]
fn mermaid_fences_render_all_six_diagram_types_as_sanitized_inline_svg() {
    let md = r#"# Architecture

```mermaid
flowchart TD
  A[Author] --> B{Sanitizer}
  B -->|OK| C([SVG])
```

```mermaid
sequenceDiagram
  participant Author
  participant markdev-html
  participant Sanitizer
  Author->>markdev-html: Parse Mermaid
  markdev-html->>Sanitizer: Validate SVG
  Sanitizer-->>Author: Embed Static Output
```

```mermaid
classDiagram
  class Engine {
    +render(src)
  }
  class Sanitizer
  Engine --> Sanitizer : validates
```

```mermaid
stateDiagram-v2
  [*] --> Parsing
  Parsing --> Rendered : valid
  Rendered --> [*]
```

```mermaid
erDiagram
  Document ||--o{ Diagram : contains
  Document {
    string id PK
    string title
  }
  Diagram {
    string id PK
    string mermaid_src
  }
```

```mermaid
gantt
  title Export Pipeline
  dateFormat YYYY-MM-DD
  section Core
  Parser :done, p1, 2026-01-01, 4d
  Layout :active, l1, after p1, 3d
```
"#;

    let html = render_document(md, "Mermaid Showcase").expect("should export");
    // Closed CSP stays intact with zero JavaScript.
    assert!(html.contains("default-src 'none'"));
    assert!(!html.to_ascii_lowercase().contains("<script"));

    for kind in ["flowchart", "sequence", "class", "state", "er", "gantt"] {
        assert!(
            html.contains(&format!("data-mermaid-kind=\"{kind}\"")),
            "missing rendered diagram kind {kind}"
        );
    }
    assert_eq!(html.matches("<figure class=\"mermaid-diagram\"").count(), 6);
    assert_eq!(
        html.matches("<details class=\"mermaid-source\">").count(),
        6
    );
    assert_eq!(
        html.matches("<svg xmlns=\"http://www.w3.org/2000/svg\"")
            .count(),
        6
    );
}

#[cfg(feature = "mermaid")]
#[test]
fn invalid_and_hostile_mermaid_blocks_fall_back_without_failing_export() {
    let md = r#"```mermaid
sequenceDiagram
  loop Broken
    A->>B: Missing end
```

```mermaid
flowchart TD
  A["<script>alert(1)</script>"] --> B["Safe"]
```

```mermaid
flowchart TD
  A --> B
  click A "javascript:alert(1)"
```
"#;
    let html = render_document(md, "Fallback").expect("export should not fail");
    assert!(!html.to_ascii_lowercase().contains("<script>"));
    assert!(!html.to_ascii_lowercase().contains("foreignobject"));
    assert!(!html.to_ascii_lowercase().contains("href=\"javascript:"));
    assert_eq!(html.matches("class=\"mermaid-fallback\"").count(), 1);
    assert_eq!(html.matches("<figure class=\"mermaid-diagram\"").count(), 2);
    assert!(html.contains("<pre tabindex=\"0\"><code class=\"language-mermaid\">"));
}

#[cfg(feature = "mermaid")]
#[test]
fn sequence_control_blocks_and_punctuated_gantt_titles_export_to_inline_svg() {
    let md = r#"```mermaid
sequenceDiagram
  Alice->>Bob: Begin
  loop Retry
    alt Cached
      Bob-->>Alice: Hit
    else Miss
      par Query
        Bob->>DB: Fetch
      and Log
        Bob->>Audit: Record
      end
    end
  end
  opt Notify
    Alice->>Bob: Ack
  end
  critical Commit
    Bob->>DB: Write
  end
  break Timeout
    DB-->>Bob: Abort
  end
  rect rgb(200, 220, 240)
    Bob-->>Alice: Done
  end
```

```mermaid
gantt
  title Release @core `v2` \ sync data: https://example.test <script>alert(1)</script>
  dateFormat YYYY-MM-DD
  section Delivery
  Parse :done, p1, 2026-01-01, 3d
  Verify :active, v1, after p1, 2d
```
"#;

    let html = render_document(md, "Mermaid Regressions").expect("export should succeed");
    assert!(html.contains("default-src 'none'"));
    assert!(!html.to_ascii_lowercase().contains("<script"));
    assert!(!html.contains("class=\"mermaid-fallback\""));
    assert_eq!(html.matches("<figure class=\"mermaid-diagram\"").count(), 2);
    assert!(html.contains("data-mermaid-kind=\"sequence\""));
    assert!(html.contains("data-mermaid-kind=\"gantt\""));
    assert!(html.contains("loop [Retry]"));
    assert!(html.contains("alt [Cached]"));
    assert!(html.contains("[Miss]"));
    assert!(html.contains("par [Query]"));
    assert!(html.contains("[Log]"));
    assert!(html.contains("opt [Notify]"));
    assert!(html.contains("critical [Commit]"));
    assert!(html.contains("break [Timeout]"));
    assert!(html.contains("rect [rgb(200, 220, 240)]"));
    assert!(html.contains("aria-label=\"Gantt chart with 2 tasks\""));
    assert!(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"));
}

#[test]
fn dynamic_csp_allows_opt_in_remote_media_while_staying_script_free() {
    let md = "![Badge](https://img.shields.io/badge/build-passing-0969da)";
    let blocked = render_document(md, "Default").expect("default render");
    assert!(blocked.contains("img-src 'self' data: file:;"));
    assert!(blocked.contains("src=\"#\""));
    assert!(
        blocked.contains("data-withheld-src=\"https://img.shields.io/badge/build-passing-0969da\"")
    );
    assert!(!blocked.contains("script-src"));

    let allowed = render_document_with_options(
        md,
        "Remote",
        &ExportOptions {
            remote_media: true,
            ..Default::default()
        },
    )
    .expect("remote media render");
    assert!(allowed.contains("img-src 'self' data: file: https: http:;"));
    assert!(allowed.contains("media-src 'self' data: file: https: http:;"));
    assert!(allowed.contains("src=\"https://img.shields.io/badge/build-passing-0969da\""));
    assert!(allowed.contains("referrerpolicy=\"no-referrer\""));
    assert!(!allowed.contains("script-src"));
    assert!(!allowed.to_ascii_lowercase().contains("<script"));
}

#[test]
fn theme_and_print_page_options_emit_expected_css_and_preserve_light_print() {
    use markdev::html::{ExportTheme, PrintMargins, PrintPaperSize};

    let dark = render_document_with_options(
        "# Print Test",
        "Print",
        &ExportOptions {
            theme: ExportTheme::Dark,
            paper_size: Some(PrintPaperSize::A4),
            margins: Some(PrintMargins::Narrow),
            ..Default::default()
        },
    )
    .expect("dark render");
    assert!(dark.contains("name=\"color-scheme\" content=\"dark\""));
    assert!(dark.contains("@media screen { :root { color-scheme: dark;"));
    assert!(dark.contains("@media print {"));
    assert!(dark.contains("@page { size: A4; margin: 0.4in; }"));

    let light = render_document_with_options(
        "# Light Test",
        "Light",
        &ExportOptions {
            theme: ExportTheme::Light,
            paper_size: Some(PrintPaperSize::Letter),
            margins: Some(PrintMargins::Wide),
            ..Default::default()
        },
    )
    .expect("light render");
    assert!(light.contains("name=\"color-scheme\" content=\"light\""));
    assert!(light.contains("@page { size: letter; margin: 1.1in; }"));
}

#[test]
fn ffi_configured_html_render_honors_json_options_and_rejects_malformed_json() {
    use markdev::ffi::md_html_render_configured;

    let source = "![Badge](https://img.shields.io/badge/ok-green)";
    let title = "Configured";
    let config = r#"{"remote_media":true,"theme":"light","paper_size":"a4","margins":"narrow"}"#;
    let handle = unsafe {
        md_html_render_configured(
            source.as_ptr(),
            source.len(),
            title.as_ptr(),
            title.len(),
            config.as_ptr(),
            config.len(),
        )
    };
    assert!(!handle.is_null());
    let mut count = 0;
    let bytes = unsafe { md_html_bytes(handle, &mut count) };
    let html = std::str::from_utf8(unsafe { std::slice::from_raw_parts(bytes, count) }).unwrap();
    assert!(html.contains("img-src 'self' data: file: https: http:;"));
    assert!(html.contains("referrerpolicy=\"no-referrer\""));
    assert!(html.contains("@page { size: A4; margin: 0.4in; }"));
    assert!(!html.contains("script-src"));
    unsafe { md_html_free(handle) };

    let bad = "{not json";
    let rejected = unsafe {
        md_html_render_configured(
            source.as_ptr(),
            source.len(),
            title.as_ptr(),
            title.len(),
            bad.as_ptr(),
            bad.len(),
        )
    };
    assert!(rejected.is_null());
}

/// The JSON options are the one surface Export Studio uses, so they must be
/// able to say everything the C option structs can — the dialect included.
/// Before, an unknown `dialect_policy` key was silently ignored and every
/// configured render came out in the Obsidian dialect whatever was asked.
#[test]
fn ffi_configured_renders_honor_the_dialect_policy_and_refuse_unknown_bits() {
    use markdev::ffi::md_html_render_configured;

    let render = |config: &str| -> Option<String> {
        let source = "Keep ==hi== and %%hidden%%.";
        let handle = unsafe {
            md_html_render_configured(
                source.as_ptr(),
                source.len(),
                b"t".as_ptr(),
                1,
                config.as_ptr(),
                config.len(),
            )
        };
        if handle.is_null() {
            return None;
        }
        let mut count = 0;
        let bytes = unsafe { md_html_bytes(handle, &mut count) };
        let html = std::str::from_utf8(unsafe { std::slice::from_raw_parts(bytes, count) })
            .unwrap()
            .to_owned();
        unsafe { md_html_free(handle) };
        Some(html)
    };

    let default = render("{}").expect("default render");
    assert!(default.contains("<mark>hi</mark>"), "{default}");
    assert!(!default.contains("%%hidden%%"), "{default}");

    let strict =
        render(r#"{"dialect_policy":{"mode":"explicit","extensions":0}}"#).expect("strict render");
    assert!(!strict.contains("<mark>"), "{strict}");
    assert!(strict.contains("==hi=="), "{strict}");
    assert!(strict.contains("%%hidden%%"), "{strict}");

    let obsidian = render(&format!(
        r#"{{"dialect_policy":{{"mode":"explicit","extensions":{SYNTAX_EXT_OBSIDIAN_VAULT}}}}}"#
    ))
    .expect("obsidian render");
    assert!(obsidian.contains("<mark>hi</mark>"), "{obsidian}");

    assert!(
        render(r#"{"dialect_policy":{"mode":"explicit","extensions":524288}}"#).is_none(),
        "unknown extension bits must be refused, not truncated"
    );
    assert!(
        render(r#"{"dialect_policy":{"mode":"sometimes"}}"#).is_none(),
        "an unknown mode must be refused"
    );
}

#[test]
fn custom_task_statuses_escape_dynamic_labels_and_style_by_status() {
    let html = render_document(
        "- [\"] quoted\n- [&] ampersand\n- [b] saved\n- [-] gone",
        "Statuses",
    )
    .unwrap();
    let body = main_of(&html);
    for expected in [
        "data-task=\"&quot;\" aria-label=\"Quote: quoted\"/>",
        "data-task=\"&amp;\" aria-label=\"Task status &amp;: ampersand\"/>",
        "data-task=\"b\" aria-label=\"Bookmark: saved\"/>",
        "data-task=\"-\" aria-label=\"Cancelled: gone\"/>",
    ] {
        assert!(body.contains(expected), "missing {expected} in {body}");
    }
    assert!(!body.contains("checked=\"\""), "{body}");
    // The status shows as a glyph in the box, and a cancelled item is struck.
    assert!(
        html.contains("input[type=\"checkbox\"][data-task]::before { content: attr(data-task); }")
    );
    assert!(html.contains("li:has(> input[type=\"checkbox\"][data-task=\"-\"]"));
}

#[test]
fn footnote_ids_avoid_heading_slug_collisions() {
    // `# fn-1` before the note, `# fnref-1` after it.
    let html = render_document(
        "# fn-1\n\nText[^1].\n\n# fnref-1\n\n[^1]: Footnote body.",
        "Collisions",
    )
    .unwrap();
    let body = main_of(&html);
    assert!(body.contains("<h1 id=\"fn-1\">"), "{body}");
    assert!(body.contains("href=\"#fn-1-2\" id=\"fnref-1-2\""), "{body}");
    assert!(body.contains("<li id=\"fn-1-2\""), "{body}");
    assert!(body.contains("href=\"#fnref-1-2\""), "{body}");

    let later = render_document(
        "Text[^1].\n\n# fn-1\n\n# fnref-1\n\n[^1]: Footnote body.",
        "Collisions",
    )
    .unwrap();
    let body = main_of(&later);
    for id in ["fn-1", "fnref-1"] {
        assert_eq!(body.matches(&format!("id=\"{id}\"")).count(), 1, "{body}");
    }
}

#[test]
fn css_transitions_are_opt_in_for_readers_without_a_motion_preference() {
    let html = render_document("# Heading\n\n> [!note]+ Fold\n> Body", "Motion").unwrap();
    let css = &html[html.find("<style>").unwrap()..html.find("</style>").unwrap()];
    let start = css
        .find("@media (prefers-reduced-motion: no-preference)")
        .expect("opt-in motion block");
    let end = start + css[start..].find("\n}").unwrap();
    assert!(css[start..end].contains(".anchor { transition: opacity .15s; }"));
    assert!(css[start..end]
        .contains("details.callout > summary::after { transition: transform .15s; }"));
    assert!(!css[..start].contains("transition:"));
    assert!(!css[end..].contains("transition:"));
}

#[test]
fn typed_palette_css_isolates_screen_themes_emits_full_print_and_accessibility_modes() {
    use markdev::html::palette::ThemePalette;
    use markdev::html::site::{export_site, SiteExportOptions};
    use markdev::html::ExportTheme;

    let auto = render_document("# Palette Test\n\n[Link](https://example.com) #tag", "Auto")
        .expect("auto render");

    // Exact CSP preserved (script-free).
    assert!(auto.contains(
        "default-src 'none'; img-src 'self' data: file:; media-src 'self' data: file:; style-src 'unsafe-inline'; font-src data:; object-src 'none'; base-uri 'none'; form-action 'none'"
    ));

    // Dark mode is scoped to @media screen so it cannot leak into @media print.
    assert!(auto.contains("@media screen and (prefers-color-scheme: dark)"));
    assert!(!auto.contains("@media (prefers-color-scheme: dark)"));

    // High-contrast and forced-colors media blocks are emitted.
    assert!(auto.contains("@media (prefers-contrast: more)"));
    assert!(auto
        .contains("@media screen and (prefers-color-scheme: dark) and (prefers-contrast: more)"));
    assert!(auto.contains("@media (forced-colors: active)"));
    assert!(auto.contains("--bg: Canvas;"));
    assert!(auto.contains("--text: CanvasText;"));

    // Print block contains the complete PRINT ThemePalette (syntax, callouts, Mermaid).
    let print_idx = auto.find("@media print {").expect("@media print block");
    let print_block = &auto[print_idx..];
    assert!(print_block.contains(&format!(
        "--hl-keyword: {};",
        ThemePalette::PRINT.hl_keyword
    )));
    assert!(print_block.contains(&format!("--caution: {};", ThemePalette::PRINT.caution)));
    assert!(print_block.contains(&format!(
        "--md-note-bg: {};",
        ThemePalette::PRINT.md_note_bg
    )));
    assert!(print_block.contains(&format!("--border: {};", ThemePalette::PRINT.border)));

    // Links are underlined by default (WCAG 2.2 SC 1.4.1).
    assert!(auto.contains("a { color: var(--link); text-decoration: underline;"));
    assert!(!auto.contains("a:not(:hover) { text-decoration: none; }"));

    // Explicit ExportTheme::Light and ExportTheme::Dark overrides are scoped to @media screen.
    let light = render_document_with_options(
        "# Light",
        "Light",
        &ExportOptions {
            theme: ExportTheme::Light,
            ..Default::default()
        },
    )
    .expect("light render");
    assert!(light.contains("@media screen { :root { color-scheme: light;"));
    assert!(!light.contains("\n:root { color-scheme: light;"));

    // Static site export shares screen-scoped theme overrides and SVG wrapper canvas.
    let scratch = Scratch::new("site_palette");
    scratch.write("index.md", b"# Home\n\n[Diagram](diagram.svg)\n\n#tag\n");
    scratch.write(
        "diagram.svg",
        br##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40"><rect width="40" height="40" fill="#111111"/></svg>"##,
    );
    let out_dir = scratch.0.join("site_out");
    let site_opts = SiteExportOptions {
        theme: ExportTheme::Light,
        ..Default::default()
    };
    export_site(&scratch.0, &out_dir, &site_opts).expect("site export");

    let index_html = std::fs::read_to_string(out_dir.join("index.html")).expect("index.html");
    assert!(index_html.contains("@media screen { :root { color-scheme: light;"));
    assert!(index_html.contains(".site-nav-link.active"));
    assert!(index_html.contains("border-inline-start: 2px solid var(--link);"));

    let svg_wrapper =
        std::fs::read_to_string(out_dir.join("diagram.svg.html")).expect("diagram.svg.html");
    assert!(svg_wrapper.contains("<figure class=\"svg-viewer\">"));
    assert!(svg_wrapper.contains(".svg-viewer {"));
}

#[test]
fn exported_document_satisfies_wcag_semantics_and_css_contracts() {
    let md = "\
# Overview & \"Quotes\"

Read the [guide](https://example.com) and check note[^alpha].

## Data Table

| Name | Score |
|:-----|------:|
| Ada  | 100   |

```rust
fn demo() -> usize { 42 }
```

    indented_code()

$$E = mc^2$$

```math
a^2 + b^2 = c^2
```

[^alpha]: Reference details.
";
    let html = render_document(md, "Accessibility Contract").expect("document should export");

    // Single-file exports stay script-free.
    assert!(
        !html.contains("<script"),
        "single-file export must stay script-free"
    );

    // Typography uses relative root units instead of hardcoded 17px/16px.
    assert!(
        html.contains("font: 1.0625rem/1.65"),
        "root font should use rem"
    );
    assert!(
        html.contains(":root { font-size: 1rem; }"),
        "mobile root font should use rem"
    );
    assert!(
        !html.contains("17px/1.65"),
        "must not hardcode 17px root font"
    );
    assert!(
        !html.contains("font-size: 16px"),
        "must not hardcode 16px root font"
    );

    // Focus-visible, reduced motion, link underlines, and print cleanup.
    assert!(
        html.contains(":focus-visible"),
        "must define :focus-visible rules"
    );
    assert!(
        html.contains("@media (prefers-reduced-motion: reduce)"),
        "must define prefers-reduced-motion rule"
    );
    assert!(
        !html.contains("a:not(:hover) { text-decoration: none; }"),
        "default link underlines must not be stripped"
    );
    assert!(html.contains(".table-wrap { overflow-x: auto;"));
    assert!(
        !html.contains("table { display: block;"),
        "table must not use display: block"
    );
    assert!(html.contains(".anchor, .footnote-backref { display: none; }"));

    // Tables wrapped in focusable .table-wrap with scope="col".
    assert!(html.contains("<div class=\"table-wrap\" tabindex=\"0\">\n<table>"));
    assert!(html.contains("<th scope=\"col\" style=\"text-align: left\">Name</th>"));
    assert!(html.contains("<th scope=\"col\" style=\"text-align: right\">Score</th>"));

    // Heading anchors carry escaped heading text rather than generic text.
    assert!(html.contains("aria-label=\"Link to section: Overview &amp; &quot;Quotes&quot;\""));
    assert!(html.contains("aria-label=\"Link to section: Data Table\""));
    assert!(!html.contains("aria-label=\"Link to this section\""));

    // Code blocks (highlighted and indented) and display math carry tabindex="0".
    assert!(html.contains("<pre tabindex=\"0\"><code class=\"language-rust\">"));
    assert!(html.contains("<pre tabindex=\"0\"><code>indented_code()"));
    assert!(
        html.contains("class=\"math math-display\" tabindex=\"0\" aria-label=\"E = mc^2\"")
            || html.contains(
                "class=\"math math-display math-source\" tabindex=\"0\" aria-label=\"E = mc^2\""
            )
    );
    #[cfg(feature = "mathml")]
    assert!(html.contains(
        "<p class=\"math math-display\" tabindex=\"0\" aria-label=\"a^2 + b^2 = c^2\" data-latex="
    ));

    // Footnotes emit accessible labels, prefixed IDs, and back-links.
    assert!(html.contains(
        "<sup class=\"footnote-reference\"><a href=\"#fn-alpha\" id=\"fnref-alpha\" role=\"doc-noteref\" aria-label=\"Footnote 1\">1</a></sup>"
    ));
    assert!(html.contains(
        "<a href=\"#fnref-alpha\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"Back to reference 1\">↩</a>"
    ));
}

#[cfg(feature = "mermaid")]
#[test]
fn mermaid_export_canvas_and_source_blocks_are_keyboard_focusable() {
    let md = "```mermaid\nflowchart LR\n  A --> B\n```\n";
    let html = render_document(md, "Mermaid A11y").expect("mermaid should export");
    assert!(html.contains("<div class=\"mermaid-canvas\" tabindex=\"0\">"));
    assert!(html.contains("<pre tabindex=\"0\"><code class=\"language-mermaid\">"));
}

#[test]
fn high_contrast_and_forced_colors_focus_rings_cover_every_focusable_export_element() {
    // Code blocks, table wraps and display math are focusable through
    // `tabindex="0"`; the base focus rule covers them, so the overrides that
    // repaint focus rings for `prefers-contrast` and `forced-colors` must too,
    // or those elements keep a ring in a colour the mode has replaced.
    let html = render_document("```rust\nfn f() {}\n```\n", "Focus").expect("render");
    let forced = &html[html
        .find("@media (forced-colors: active)")
        .expect("forced-colors block")..];
    let forced = &forced[..forced
        .find("@media print")
        .expect("print after forced-colors")];
    assert!(
        forced.contains("[tabindex]:focus-visible, ")
            || forced.contains("[tabindex]:focus-visible {")
    );
    assert!(forced.contains("button:focus-visible"));
    let contrast_rules = html
        .match_indices("@media (prefers-contrast: more)")
        .map(|(i, _)| {
            let block = &html[i..];
            &block[..block.find("\n}\n").expect("block end")]
        })
        .find(|block| block.contains("outline: 2px solid currentColor"))
        .expect("prefers-contrast focus rules");
    assert!(contrast_rules.contains("[tabindex]:focus-visible"));
    assert!(contrast_rules.contains("button:focus-visible"));
}

#[test]
fn footnote_labels_match_whatever_their_case() {
    // The parser matches labels without regard to case, so the export must too:
    // `[^Note]` and `[^note]:` are one footnote, with one number and one target.
    for source in [
        "One[^Note], two[^NOTE].\n\n[^note]: Body.",
        "[^note]: Body.\n\nOne[^Note], two[^NOTE].",
        "One[^\u{c9}tude], two[^\u{e9}tude].\n\n[^\u{c9}TUDE]: Body.",
    ] {
        let html = render_document(source, "Footnotes").unwrap();
        let body = main_of(&html);
        assert_eq!(body.matches("role=\"doc-noteref\"").count(), 2, "{body}");
        assert_eq!(
            body.matches("aria-label=\"Footnote 1\"").count(),
            2,
            "{body}"
        );
        assert_eq!(body.matches("role=\"doc-backlink\"").count(), 2, "{body}");
        for href in body.split("href=\"#").skip(1) {
            let target = href.split('"').next().unwrap();
            assert_eq!(
                body.matches(&format!(" id=\"{target}\"")).count(),
                1,
                "#{target} must exist once: {body}"
            );
        }
    }
}

#[test]
fn footnote_reference_ids_are_unique_and_backlinks_carry_their_role() {
    // The emitter (#56) and the shared a11y post-processor (#61) both label
    // footnotes. Each reference id must exist once, on the link the backref
    // returns to, and the backref keeps its DPUB-ARIA role, whichever of the
    // two wrote it.
    let html = render_document("A[^n] and again[^n].\n\n[^n]: Note.\n", "Notes").expect("render");
    assert_eq!(html.matches("id=\"fnref-n\"").count(), 1, "{html}");
    assert_eq!(html.matches("id=\"fnref-n-2\"").count(), 1, "{html}");
    assert!(
        html.contains("<a href=\"#fn-n\" id=\"fnref-n\" role=\"doc-noteref\""),
        "{html}"
    );
    assert!(
        html.contains("<a href=\"#fnref-n\" class=\"footnote-backref\" role=\"doc-backlink\""),
        "{html}"
    );
    assert!(
        html.contains("<a href=\"#fnref-n-2\" class=\"footnote-backref\" role=\"doc-backlink\""),
        "{html}"
    );
}

#[test]
fn file_access_confinement_blocks_file_urls_and_csp_file_sources() {
    use markdev::html::{render_fragment, FileAccess};

    let md = r"[Passwd](file:///etc/passwd) [Localhost](file://localhost/etc/hosts) ![Pic](file:///etc/passwd) ![Backslash](/\evil.com/tracker.png) [UNC](\\\\evil.com/share) [Mixed](\\/evil.com/x)";

    for confined in [FileAccess::None, FileAccess::Vault] {
        let opts = ExportOptions {
            file_access: confined,
            remote_media: false,
            ..Default::default()
        };
        let doc = render_document_with_options(md, "Confined", &opts).expect("confined doc");
        assert!(
            !doc.contains("file:///etc/passwd"),
            "file: URL must be rewritten under {confined:?}: {doc}"
        );
        assert!(
            !doc.contains("file://localhost/etc/hosts"),
            "file://localhost URL must be rewritten under {confined:?}: {doc}"
        );
        assert!(
            !doc.contains("evil.com"),
            "backslash network-path URLs must be rewritten to # without data-withheld-src: {doc}"
        );
        assert!(
            !doc.contains("data-withheld-src"),
            "disallowed backslash URLs must not be treated as withheld remote media: {doc}"
        );
        assert!(
            doc.contains("img-src 'self' data:; media-src 'self' data:;"),
            "confined CSP must omit file: from img-src/media-src: {doc}"
        );
        assert!(
            !doc.contains("file:"),
            "no file: source should remain: {doc}"
        );

        let frag = render_fragment(md, &opts).expect("confined fragment");
        assert!(!frag.html.contains("file:///etc/passwd"));
        assert!(!frag.html.contains("file://localhost/etc/hosts"));
        assert!(!frag.html.contains("evil.com"));

        let remote_opts = ExportOptions {
            file_access: confined,
            remote_media: true,
            ..Default::default()
        };
        let remote_doc =
            render_document_with_options(md, "Confined Remote", &remote_opts).expect("remote doc");
        assert!(
            remote_doc.contains(
                "img-src 'self' data: https: http:; media-src 'self' data: https: http:;"
            ),
            "confined remote CSP must omit file:: {remote_doc}"
        );
        assert!(!remote_doc.contains("file:"));
        assert!(!remote_doc.contains("evil.com"));
    }

    let unrestricted = render_document_with_options(
        md,
        "Unrestricted",
        &ExportOptions {
            file_access: FileAccess::Unrestricted,
            remote_media: false,
            ..Default::default()
        },
    )
    .expect("unrestricted doc");
    assert!(unrestricted.contains("href=\"file:///etc/passwd\""));
    assert!(unrestricted.contains("img-src 'self' data: file:; media-src 'self' data: file:;"));
    assert!(
        !unrestricted.contains("evil.com"),
        "backslash network-path URLs remain blocked even under Unrestricted: {unrestricted}"
    );
}
