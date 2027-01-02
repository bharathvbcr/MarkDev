//! Whole-vault export as a linked static site.

use std::path::{Path, PathBuf};

use markdev::html::{DialectPolicy, SyntaxExtensions};
use markdev::site::{export_site, SiteExportError, SiteExportOptions};

struct Scratch(PathBuf);

impl Scratch {
    fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "markdev-site-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn write(&self, name: &str, bytes: &[u8]) {
        let path = self.0.join(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, bytes).unwrap();
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn read(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

const PNG_1X1: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
];

#[test]
fn every_note_becomes_a_page_linked_to_the_others() {
    let vault = Scratch::new("vault");
    vault.write(".obsidian/app.json", b"{}");
    vault.write(
        "Home.md",
        b"# Home\n\nSee [[Roadmap]], [[Roadmap#Q3|Q3]] and [the log](Daily/Log.md).\n\n![[Roadmap#Q3]]\n\n![[pixel.png]]",
    );
    vault.write(
        "Projects/Roadmap.md",
        b"# Roadmap\n\n## Q3\n\nShip ==it==.\n",
    );
    vault.write("Daily/Log.md", b"Back to [[Home]].");
    vault.write("attachments/pixel.png", PNG_1X1);
    vault.write(".trash/Old.md", b"hidden");
    let out = vault.0.join("_site");

    let report = export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    assert_eq!(report.pages, 3, "{report:?}");
    assert!(report.skipped.is_empty());
    assert!(!report.truncated);

    let home = read(&out.join("Home.html"));
    assert!(
        home.contains("href=\"Projects/Roadmap.html\""),
        "wikilink to page"
    );
    assert!(home.contains("href=\"Projects/Roadmap.html#q3\""));
    assert!(
        home.contains("href=\"Daily/Log.html\""),
        "markdown link to page"
    );
    assert!(
        home.contains("<mark>it</mark>"),
        "embedded section is transcluded"
    );
    assert!(home.contains("src=\"data:image/png;base64,"));

    let log = read(&out.join("Daily/Log.html"));
    assert!(log.contains("href=\"../Home.html\""));

    let index = read(&report.index);
    assert!(index.contains("href=\"Home.html\""));
    assert!(index.contains("href=\"Projects/Roadmap.html\""));
    assert!(index.contains("<h2 id=\"projects\">Projects"));
    assert!(!out.join(".trash").exists());
    assert!(
        !out.join("_site").exists(),
        "the site does not export itself"
    );
}

#[test]
fn the_site_cannot_overwrite_the_vault() {
    let vault = Scratch::new("self");
    vault.write("Note.md", b"x");
    assert_eq!(
        export_site(&vault.0, &vault.0, &SiteExportOptions::default()),
        Err(SiteExportError::OutputIsVault)
    );
}

#[test]
fn a_second_export_replaces_pages_in_place() {
    let vault = Scratch::new("again");
    vault.write("Note.md", b"First");
    let out = vault.0.join("site");
    export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    vault.write("Note.md", b"Second");
    let report = export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    assert_eq!(report.pages, 1);
    let page = read(&out.join("Note.html"));
    assert!(page.contains("Second") && !page.contains("First"));
    let leftovers = std::fs::read_dir(&out)
        .unwrap()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
        .count();
    assert_eq!(leftovers, 0);
}

#[test]
fn site_export_confines_reads_to_vault_root_and_does_not_embed_outside_files() {
    let scratch = Scratch::new("confinement");
    let outside = scratch.0.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    let outside_image = outside.join("secret.svg");
    let secret_svg =
        b"<svg xmlns=\"http://www.w3.org/2000/svg\"><text>CONFIDENTIAL-DATA-12345</text></svg>";
    std::fs::write(&outside_image, secret_svg).unwrap();
    let outside_note = outside.join("Secret.md");
    std::fs::write(&outside_note, b"# Secret Note\n\nCONFIDENTIAL-NOTE-BODY").unwrap();

    let vault_dir = scratch.0.join("vault");
    std::fs::create_dir_all(&vault_dir).unwrap();
    let vault = Scratch(vault_dir);
    vault.write(".obsidian/app.json", b"{}");
    vault.write("attachments/inside.png", PNG_1X1);
    vault.write("InsideNote.md", b"# Inside\n\nINSIDE-NOTE-BODY");

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        symlink(&outside_image, vault.0.join("escaping.svg")).unwrap();
        symlink(&outside_note, vault.0.join("EscapingNote.md")).unwrap();
    }

    let mut note_content = format!(
        "# Security Test\n\n\
        ![inside](attachments/inside.png)\n\n\
        ![[InsideNote]]\n\n\
        ![abs]({})\n\n\
        ![file](file://{})\n\n\
        ![rel](../outside/secret.svg)\n\n\
        ![[../../outside/Secret]]\n\n",
        outside_image.display(),
        outside_image.display(),
    );
    #[cfg(unix)]
    note_content.push_str("![sym](escaping.svg)\n\n![[EscapingNote]]\n\n");

    vault.write("Note.md", note_content.as_bytes());

    let out = scratch.0.join("site");
    let report = export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    assert_eq!(report.pages, 2);

    let html = read(&out.join("Note.html"));

    // Inside image is embedded as base64 data URI
    assert!(
        html.contains("src=\"data:image/png;base64,"),
        "inside image should be embedded: {html}"
    );

    // Inside note is transcluded
    assert!(
        html.contains("INSIDE-NOTE-BODY"),
        "inside note should be transcluded: {html}"
    );

    // Outside image bytes MUST NOT appear in the site output
    assert!(
        !html.contains("CONFIDENTIAL-DATA-12345"),
        "raw outside file bytes appeared in site export: {html}"
    );
    assert!(
        !html.contains("Q09ORklERU5USUFMLURBVEEtMTIzNDU"),
        "base64 outside file bytes appeared in site export: {html}"
    );
    assert!(
        !html.contains("data:image/svg+xml;base64,"),
        "outside SVG was embedded in site export: {html}"
    );

    // Outside note content MUST NOT be transcluded
    assert!(
        !html.contains("CONFIDENTIAL-NOTE-BODY"),
        "outside note content was transcluded in site export: {html}"
    );

    // Refused embeds are not silently dropped: they stay visible as broken/withheld markers
    assert!(
        html.contains("alt=\"abs\""),
        "alt text for abs embed missing: {html}"
    );
    assert!(
        html.contains("alt=\"file\""),
        "alt text for file embed missing: {html}"
    );
    assert!(
        html.contains("alt=\"rel\""),
        "alt text for rel embed missing: {html}"
    );
    assert!(
        html.contains("Secret") && html.contains("embed-link"),
        "withheld note embed link missing: {html}"
    );
    #[cfg(unix)]
    {
        assert!(
            html.contains("alt=\"sym\""),
            "alt text for symlink embed missing: {html}"
        );
        assert!(
            html.contains("EscapingNote") && html.contains("embed-link"),
            "withheld escaping note embed link missing: {html}"
        );
    }
}

#[test]
fn site_export_wraps_linked_svgs_in_csp_protected_html_pages() {
    let scratch = Scratch::new("svg-wrappers");
    let vault_dir = scratch.0.join("vault");
    std::fs::create_dir_all(&vault_dir).unwrap();
    let vault = Scratch(vault_dir);
    vault.write(".obsidian/app.json", b"{}");
    vault.write(
        "Home.md",
        b"# Diagrams\n\nSee [Architecture](assets/arch.svg) and [[arch.svg]].\n\n![Inline](assets/arch.svg)\n",
    );
    vault.write(
        "assets/arch.svg",
        br##"<?xml version="1.0"?>
<!DOCTYPE svg [<!ENTITY x "bad">]>
<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" onload="alert(1)">
  <script>alert('xss')</script>
  <rect width="32" height="32" fill="#0969da" onclick="evil()"/>
</svg>"##,
    );

    let out = scratch.0.join("site");
    let report = export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    assert_eq!(report.pages, 1);

    let home = read(&out.join("Home.html"));
    assert!(
        home.contains("href=\"assets/arch.svg.html\""),
        "markdown and wiki links to .svg must point at CSP wrapper: {home}"
    );
    assert!(
        !home.contains("href=\"assets/arch.svg\""),
        "must not link directly to raw .svg file: {home}"
    );

    let wrapper_path = out.join("assets/arch.svg.html");
    assert!(wrapper_path.exists(), "SVG wrapper page must be generated");
    let wrapper = read(&wrapper_path);
    assert!(
        wrapper.contains(
            "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src 'self' data:; media-src 'self' data:; style-src 'unsafe-inline'; font-src data:; object-src 'none'; base-uri 'none'; form-action 'none'\">"
        ),
        "wrapper must include confined vault CSP meta tag without file:: {wrapper}"
    );
    assert!(
        wrapper.contains("<img src=\"data:image/svg+xml;base64,"),
        "wrapper must embed sanitized SVG inside <img> data URI: {wrapper}"
    );
    // Decode the embedded data URI and confirm unsafe constructs were stripped.
    let prefix = "src=\"data:image/svg+xml;base64,";
    let start = wrapper.find(prefix).unwrap() + prefix.len();
    let end = wrapper[start..].find('"').unwrap() + start;
    let b64 = &wrapper[start..end];
    let decoded = decode_base64(b64);
    let svg_text = String::from_utf8(decoded).unwrap();
    assert!(!svg_text.contains("<script"));
    assert!(!svg_text.contains("onload"));
    assert!(!svg_text.contains("onclick"));
    assert!(!svg_text.contains("DOCTYPE"));
    assert!(svg_text.contains("<rect width=\"32\" height=\"32\" fill=\"#0969da\"/>"));
}

fn decode_base64(input: &str) -> Vec<u8> {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = Vec::new();
    let mut buf: u32 = 0;
    let mut bits: u32 = 0;
    for b in input.bytes() {
        if b == b'=' {
            break;
        }
        let val = TABLE.iter().position(|&c| c == b).expect("valid base64") as u32;
        buf = (buf << 6) | val;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xFF) as u8);
        }
    }
    out
}

#[cfg(feature = "mermaid")]
#[test]
fn vault_site_export_renders_mermaid_as_inline_svg_with_source_disclosure() {
    let scratch = Scratch::new("site-mermaid");
    let vault = Scratch::new("vault-mermaid");
    vault.write(
        "Architecture.md",
        b"# Architecture\n\n```mermaid\nsequenceDiagram\n  Author->>Renderer: Export\n  Renderer-->>Author: Inline SVG\n```\n",
    );

    let out = scratch.0.join("site");
    let report = export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    assert_eq!(report.pages, 1);

    let html = read(&out.join("Architecture.html"));
    assert!(html.contains("<figure class=\"mermaid-diagram\" data-mermaid-kind=\"sequence\">"));
    assert!(html.contains("<svg xmlns=\"http://www.w3.org/2000/svg\""));
    assert!(html.contains("<details class=\"mermaid-source\">"));
    assert!(html.contains("default-src 'none'"));
    assert!(!html.to_ascii_lowercase().contains("<script"));
}

#[test]
fn site_export_preserves_index_md_bundles_assets_and_emits_nav_backlinks_search_and_discovery() {
    use markdev::site::{export_site, render_site_preview_page, SiteExportOptions, SiteHomePage};

    let scratch = Scratch::new("full-site");
    let outside = scratch.0.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::write(outside.join("secret.pdf"), b"%PDF-1.4 SECRET").unwrap();

    let vault_dir = scratch.0.join("docs-vault");
    std::fs::create_dir_all(&vault_dir).unwrap();
    let vault = Scratch(vault_dir);
    vault.write(
        "index.md",
        b"# MarkDev Documentation Vault\n\nCustom homepage.\n\n![Badge](https://img.shields.io/badge/build-passing-0969da)\n\nSee [[Getting Started]] and [Spec](assets/spec.pdf) and ![Audio](assets/demo.mp3) and [Outside](../outside/secret.pdf).\n",
    );
    vault.write(
        "guides/Getting Started.md",
        b"# Getting Started\n\nReturn to [[index|Overview]] or see [[CLI Commands]].\n",
    );
    vault.write(
        "api/CLI Commands.md",
        b"# CLI Commands\n\nBack to [[index|Overview]].\n",
    );
    vault.write("assets/spec.pdf", b"%PDF-1.4\n1 0 obj\n<<>>\nendobj\n");
    vault.write("assets/demo.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x00");

    let out = scratch.0.join("site-out");
    let opts = SiteExportOptions {
        remote_media: true,
        base_url: Some("https://docs.example.com/".to_owned()),
        home_page: SiteHomePage::PreserveIndex,
        copy_assets: true,
        navigation: true,
        backlinks: true,
        search: true,
        sitemap: true,
        robots: true,
        llms_txt: true,
        rss: true,
        ..Default::default()
    };

    let report = export_site(&vault.0, &out, &opts).unwrap();
    assert_eq!(report.pages, 3);
    assert_eq!(report.copied_assets, 2);
    assert!(report.skipped.is_empty());

    // 1. Custom index.md is preserved (not clobbered by directory listing)
    let index_html = read(&out.join("index.html"));
    assert!(index_html.contains("MarkDev Documentation Vault"));
    assert!(index_html.contains("Custom homepage."));
    // 2. Remote media allowed when opted in, with no-referrer, and without file:
    assert!(index_html.contains("img-src 'self' data: https: http:;"));
    assert!(index_html.contains("media-src 'self' data: https: http:;"));
    assert!(!index_html.contains("img-src 'self' data: file:"));
    assert!(!index_html.contains("file:"));
    assert!(index_html.contains("referrerpolicy=\"no-referrer\""));
    // 3. CSP allows only 'self' scripts, never 'unsafe-inline'
    assert!(index_html.contains("script-src 'self'; connect-src 'self';"));
    assert!(!index_html.contains("script-src 'unsafe-inline'"));
    assert!(index_html.contains("<script src=\"search-index.js\" defer></script>"));
    assert!(index_html.contains("<script src=\"search.js\" defer></script>"));
    // 4. Folder navigation and backlinks
    assert!(index_html.contains("<nav class=\"site-nav\""));
    assert!(index_html.contains("<details class=\"site-nav-folder\" open>"));
    assert!(index_html.contains("<section class=\"site-backlinks\""));
    assert!(index_html.contains("Getting Started"));
    assert!(index_html.contains("CLI Commands"));
    // 5. Bundled PDF & audio assets inside output/ with local relative hrefs
    assert!(out.join("assets/spec.pdf").exists());
    assert!(out.join("assets/demo.mp3").exists());
    assert!(index_html.contains("href=\"assets/spec.pdf\""));
    assert!(index_html.contains("src=\"assets/demo.mp3\""));
    // Outside-vault PDF must NOT be copied
    assert!(!out.join("secret.pdf").exists());
    assert!(!out.join("outside/secret.pdf").exists());

    // Nested page has `../` root prefix for scripts, nav, and backlinks
    let guide_html = read(&out.join("guides/Getting Started.html"));
    assert!(guide_html.contains("data-site-root=\"../\""));
    assert!(guide_html.contains("<script src=\"../search.js\" defer></script>"));
    assert!(guide_html.contains("href=\"../index.html\""));

    // 6. Search files
    let search_json = read(&out.join("search-index.json"));
    let parsed: serde_json::Value = serde_json::from_str(&search_json).expect("valid JSON");
    let arr = parsed.as_array().expect("array of search entries");
    assert_eq!(arr.len(), 3);
    assert!(out.join("search-index.js").exists());
    assert!(out.join("search.js").exists());

    // 7. Discovery files with normalized base URL
    let sitemap = read(&out.join("sitemap.xml"));
    assert!(sitemap.contains("<loc>https://docs.example.com/index.html</loc>"));
    assert!(sitemap.contains("<loc>https://docs.example.com/guides/Getting%20Started.html</loc>"));

    let robots = read(&out.join("robots.txt"));
    assert!(robots.contains("User-agent: *"));
    assert!(robots.contains("Sitemap: https://docs.example.com/sitemap.xml"));

    let llms = read(&out.join("llms.txt"));
    assert!(llms.contains("# docs-vault"));
    assert!(llms.contains("https://docs.example.com/index.html"));

    let rss = read(&out.join("rss.xml"));
    assert!(rss.contains("<rss version=\"2.0\">"));
    assert!(rss.contains("<link>https://docs.example.com</link>"));
    assert!(rss.contains("<title>MarkDev Documentation Vault</title>"));

    // 8. In-memory site preview works without writing files
    let preview = render_site_preview_page(&vault.0, None, &opts).unwrap();
    assert!(preview.contains("MarkDev Documentation Vault"));
    assert!(preview.contains("class=\"site-nav\""));
    assert!(preview.contains("id=\"markdev-search-input\""));
    assert!(!preview.contains("<script"));
}

#[cfg(feature = "ffi")]
#[test]
fn ffi_site_export_and_preview_configured_work_end_to_end() {
    use markdev::ffi::{
        md_html_bytes, md_html_free, md_site_export_configured, md_site_preview_configured,
    };

    let scratch = Scratch::new("ffi-site");
    let vault = Scratch(scratch.0.join("vault"));
    std::fs::create_dir_all(&vault.0).unwrap();
    vault.write("index.md", b"# Home\n\nWelcome to [[Guide]].");
    vault.write("Guide.md", b"# Guide\n\nBack to [[index]].");
    let out = scratch.0.join("out");

    let vault_s = vault.0.to_string_lossy();
    let out_s = out.to_string_lossy();
    let config =
        r#"{"base_url":"https://example.org","search":true,"navigation":true,"backlinks":true}"#;

    let handle = unsafe {
        md_site_export_configured(
            vault_s.as_ptr(),
            vault_s.len(),
            out_s.as_ptr(),
            out_s.len(),
            config.as_ptr(),
            config.len(),
        )
    };
    assert!(!handle.is_null());
    let mut len = 0;
    let ptr = unsafe { md_html_bytes(handle, &mut len) };
    let json_str = std::str::from_utf8(unsafe { std::slice::from_raw_parts(ptr, len) }).unwrap();
    let val: serde_json::Value = serde_json::from_str(json_str).unwrap();
    assert_eq!(val["pages"], 2);
    unsafe { md_html_free(handle) };

    assert!(out.join("search-index.json").exists());
    assert!(out.join("sitemap.xml").exists());

    let preview_handle = unsafe {
        md_site_preview_configured(
            vault_s.as_ptr(),
            vault_s.len(),
            std::ptr::null(),
            0,
            config.as_ptr(),
            config.len(),
        )
    };
    assert!(!preview_handle.is_null());
    let mut plen = 0;
    let pptr = unsafe { md_html_bytes(preview_handle, &mut plen) };
    let preview_html =
        std::str::from_utf8(unsafe { std::slice::from_raw_parts(pptr, plen) }).unwrap();
    assert!(preview_html.contains("Welcome to"));
    assert!(preview_html.contains("site-nav"));
    unsafe { md_html_free(preview_handle) };
}

/// An attachment the vault reaches only through a symlink pointing outside it
/// is not the vault's to publish — even when a note links to it by name, which
/// is the only way it would ever be considered for copying at all.
#[test]
fn site_export_copies_pdf_audio_and_video_attachments_but_never_a_symlink_escaping_the_vault() {
    let scratch = Scratch::new("site-assets");
    let outside = scratch.0.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    let outside_pdf = outside.join("secret.pdf");
    std::fs::write(&outside_pdf, b"%PDF-1.4 SECRET-OUTSIDE").unwrap();

    let vault_dir = scratch.0.join("vault");
    std::fs::create_dir_all(&vault_dir).unwrap();
    let vault = Scratch(vault_dir);
    vault.write("docs/spec.pdf", b"%PDF-1.4 INSIDE-SPEC");
    vault.write("media/clip.mp3", b"ID3-AUDIO-BYTES");
    vault.write("media/demo.mp4", b"FTYP-VIDEO-BYTES");
    vault.write(
        "Home.md",
        b"# Media\n\n![[spec.pdf]]\n\n![[clip.mp3]]\n\n![[demo.mp4]]\n\n[Read Spec](docs/spec.pdf)\n\n\
          [Escape](docs/escaping.pdf)\n\n![[escaping.pdf]]\n",
    );
    vault.write(
        "Sub/Nested.md",
        b"# Nested\n\n![[spec.pdf]]\n\n[Escape again](../docs/escaping.pdf)\n",
    );

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        symlink(&outside_pdf, vault.0.join("docs/escaping.pdf")).unwrap();
    }

    let out = scratch.0.join("site");
    let report = export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    assert_eq!(report.pages, 2);
    assert_eq!(
        report.copied_assets, 3,
        "only the three in-vault attachments"
    );

    assert_eq!(
        std::fs::read(out.join("docs/spec.pdf")).unwrap(),
        b"%PDF-1.4 INSIDE-SPEC"
    );
    assert_eq!(
        std::fs::read(out.join("media/clip.mp3")).unwrap(),
        b"ID3-AUDIO-BYTES"
    );
    assert_eq!(
        std::fs::read(out.join("media/demo.mp4")).unwrap(),
        b"FTYP-VIDEO-BYTES"
    );
    assert!(
        !out.join("docs/escaping.pdf").exists(),
        "a referenced symlink escaping the vault must not be copied into output"
    );
    let mut stack = vec![out.clone()];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                stack.push(path);
            } else {
                let bytes = std::fs::read(&path).unwrap();
                assert!(
                    !bytes.windows(14).any(|w| w == b"SECRET-OUTSIDE"),
                    "outside bytes leaked into {}",
                    path.display()
                );
            }
        }
    }

    let home = read(&out.join("Home.html"));
    assert!(
        home.contains("href=\"docs/spec.pdf\""),
        "Home PDF link: {home}"
    );
    assert!(
        home.contains("src=\"media/clip.mp3\""),
        "Home audio embed: {home}"
    );
}

/// The golden fixture is the default feature set's output — the vault's code
/// fences are highlighted only with `highlight` — so it, and the helpers that
/// build it, are compiled under exactly that feature set.
#[cfg(all(feature = "highlight", feature = "mathml", feature = "mermaid"))]
mod golden {
    use super::*;

    /// FNV-1a over the bytes: a stable, dependency-free fingerprint for the
    /// golden comparison below. `DefaultHasher` is not guaranteed stable across
    /// Rust releases, so it cannot back a committed fixture.
    fn fnv1a64(bytes: &[u8]) -> u64 {
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        for byte in bytes {
            hash ^= u64::from(*byte);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
        hash
    }

    /// Every file under `root`, hidden ones included, as
    /// `relative-path<TAB>length<TAB>fnv1a64` lines in path order — so a leftover
    /// staging folder or temporary file shows up as a difference too.
    fn site_fingerprint(root: &Path) -> Vec<String> {
        let mut lines = Vec::new();
        let mut stack = vec![root.to_path_buf()];
        while let Some(dir) = stack.pop() {
            for entry in std::fs::read_dir(&dir).unwrap() {
                let entry = entry.unwrap();
                let path = entry.path();
                if entry.file_type().unwrap().is_dir() {
                    stack.push(path);
                    continue;
                }
                let bytes = std::fs::read(&path).unwrap();
                let relative = path
                    .strip_prefix(root)
                    .unwrap()
                    .to_string_lossy()
                    .replace('\\', "/");
                lines.push(format!(
                    "{relative}\t{}\t{:016x}",
                    bytes.len(),
                    fnv1a64(&bytes)
                ));
            }
        }
        lines.sort();
        lines
    }

    /// A moderate vault: nested folders, wikilinks and Markdown links in both
    /// directions, frontmatter titles, an `index.md` and a `README.md`, copied
    /// attachments, an SVG and code. Modification times are pinned, because they
    /// reach `sitemap.xml` and `rss.xml`.
    fn write_golden_vault(vault: &Path) {
        let write = |name: &str, bytes: &[u8]| {
            let path = vault.join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, bytes).unwrap();
        };
        write(
            "index.md",
            b"# Golden Vault\n\nStart at [[README]] or [[Topic 0]].\n\n[Spec](assets/spec.pdf)\n",
        );
        write(
            "README.md",
            b"---\ntitle: Read Me First\n---\n\n# Readme\n\nSee [[index|Home]] and [[Topic 3]].\n",
        );
        write("assets/spec.pdf", b"%PDF-1.4\n1 0 obj\n<<>>\nendobj\n");
        write("assets/clip.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x00");
        write(
            "assets/mark.svg",
            b"<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\"><rect width=\"10\" height=\"10\"/></svg>",
        );
        for i in 0..60 {
            let folder = ["", "guides/", "api/", "guides/deep/"][i % 4];
            let next = (i + 1) % 60;
            let previous = (i + 59) % 60;
            let body = format!(
                "# Topic {i}\n\nThis is topic {i} in the golden vault, with **bold**, `code`, and ==highlight==.\n\n\
                 ## Links\n\nNext: [[Topic {next}]]. Previous: [[Topic {previous}|the one before]].\n\n\
                 - item one\n- item two with [Spec](/assets/spec.pdf)\n\n\
                 ```rust\nfn topic_{i}() -> u32 {{ {i} }}\n```\n\n\
                 ![[clip.mp3]]\n\n![mark](/assets/mark.svg)\n\n> [!NOTE]\n> Callout in topic {i}.\n"
            );
            write(&format!("{folder}Topic {i}.md"), body.as_bytes());
        }
        let pinned = std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_767_225_600);
        let mut stack = vec![vault.to_path_buf()];
        while let Some(dir) = stack.pop() {
            for entry in std::fs::read_dir(&dir).unwrap() {
                let entry = entry.unwrap();
                if entry.file_type().unwrap().is_dir() {
                    stack.push(entry.path());
                } else {
                    std::fs::File::options()
                        .write(true)
                        .open(entry.path())
                        .unwrap()
                        .set_modified(pinned)
                        .unwrap();
                }
            }
        }
    }

    /// The site a moderate vault exports to is pinned byte for byte, for each
    /// home-page strategy. Regenerate the fixture only for an intended output
    /// change: `MARKDEV_BLESS_SITE_GOLDEN=1 cargo test --test site_export`.
    #[test]
    fn site_export_of_a_moderate_vault_matches_the_golden_fingerprint() {
        use markdev::site::{export_site, SiteExportOptions, SiteHomePage};

        let scratch = Scratch::new("golden");
        let vault = scratch.0.join("Golden Vault");
        write_golden_vault(&vault);

        let mut actual = Vec::new();
        for (label, home_page) in [
            ("preserve-index", SiteHomePage::PreserveIndex),
            ("generate-directory", SiteHomePage::GenerateDirectory),
            ("redirect-to-readme", SiteHomePage::RedirectToReadme),
        ] {
            let out = scratch.0.join(format!("site-{label}"));
            let options = SiteExportOptions {
                base_url: Some("https://golden.example.com".to_owned()),
                home_page,
                search: true,
                ..Default::default()
            };
            let report = export_site(&vault, &out, &options).unwrap();
            assert!(report.skipped.is_empty(), "{label}: {:?}", report.skipped);
            actual.push(format!(
                "[{label}] pages={} assets={}",
                report.pages, report.copied_assets
            ));
            actual.extend(site_fingerprint(&out));
        }
        let actual = actual.join("\n") + "\n";

        let fixture =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/site_export_golden.txt");
        if std::env::var_os("MARKDEV_BLESS_SITE_GOLDEN").is_some() {
            std::fs::write(&fixture, &actual).unwrap();
        }
        let expected = read(&fixture);
        assert_eq!(
            actual, expected,
            "site output drifted from the golden fingerprint"
        );
    }
}

#[test]
fn site_export_auto_detect_is_opt_in_and_never_climbs_to_a_parent_dot_obsidian() {
    let scratch = Scratch::new("dialect-auto");
    let outer = scratch.0.join("outer_obsidian");
    let plain_child = outer.join("plain_docs");
    std::fs::create_dir_all(outer.join(".obsidian")).unwrap();
    std::fs::create_dir_all(&plain_child).unwrap();

    let probe = b"Keep %%hidden%% and ==hi== and #tag and [[Wiki]].\n";
    std::fs::write(plain_child.join("README.md"), probe).unwrap();

    // Opted-in AutoDetectVault does NOT climb to `outer/.obsidian`.
    let out_strict = scratch.0.join("site_strict");
    let report = export_site(
        &plain_child,
        &out_strict,
        &SiteExportOptions {
            dialect_policy: DialectPolicy::AutoDetectVault,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(report.pages, 1);
    let strict_html = read(&out_strict.join("README.html"));
    assert!(strict_html.contains("%%hidden%%"), "{strict_html}");
    assert!(strict_html.contains("==hi=="), "{strict_html}");
    assert!(!strict_html.contains("<mark>"), "{strict_html}");
    assert!(!strict_html.contains("class=\"tag\""), "{strict_html}");
    assert!(strict_html.contains("[[Wiki]]"), "{strict_html}");

    // Explicit Obsidian override enables Obsidian extensions even without `.obsidian`.
    let out_explicit_obsidian = scratch.0.join("site_explicit_obsidian");
    export_site(
        &plain_child,
        &out_explicit_obsidian,
        &SiteExportOptions {
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::obsidian_vault()),
            ..Default::default()
        },
    )
    .unwrap();
    let obsidian_html = read(&out_explicit_obsidian.join("README.html"));
    assert!(!obsidian_html.contains("%%hidden%%"), "{obsidian_html}");
    assert!(obsidian_html.contains("<mark>hi</mark>"), "{obsidian_html}");
    assert!(obsidian_html.contains("class=\"tag\""), "{obsidian_html}");

    // Explicit strict GFM override suppresses Obsidian extensions even inside a `.obsidian` vault.
    std::fs::write(outer.join("Note.md"), probe).unwrap();
    let out_explicit_strict = scratch.0.join("site_explicit_strict");
    export_site(
        &outer,
        &out_explicit_strict,
        &SiteExportOptions {
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::strict_gfm()),
            ..Default::default()
        },
    )
    .unwrap();
    let forced_strict = read(&out_explicit_strict.join("Note.html"));
    assert!(forced_strict.contains("%%hidden%%"), "{forced_strict}");
    assert!(!forced_strict.contains("<mark>"), "{forced_strict}");
}

/// A folder of notes is an Obsidian vault to every other surface whether or
/// not it carries `.obsidian`, so the site must render it as one too:
/// auto-detection is opt-in, and a default that silently fell back to strict
/// GFM published every `[[link]]` as literal brackets.
#[test]
fn site_export_defaults_to_the_obsidian_dialect_in_a_folder_without_dot_obsidian() {
    assert_eq!(
        SiteExportOptions::default().dialect_policy,
        DialectPolicy::Explicit(SyntaxExtensions::obsidian_vault())
    );

    let scratch = Scratch::new("dialect-default");
    let vault = Scratch(scratch.0.join("plain"));
    std::fs::create_dir_all(&vault.0).unwrap();
    vault.write(
        "Home.md",
        b"Keep %%hidden%% and ==hi== and #tag and [[Other]].\n",
    );
    vault.write("Other.md", b"# Other\n");

    let check = |html: &str| {
        assert!(!html.contains("%%hidden%%"), "{html}");
        assert!(html.contains("<mark>hi</mark>"), "{html}");
        assert!(html.contains("class=\"tag\""), "{html}");
        assert!(!html.contains("[[Other]]"), "{html}");
        assert!(html.contains("href=\"Other.html\""), "{html}");
    };

    let out = scratch.0.join("site");
    export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    check(&read(&out.join("Home.html")));

    #[cfg(feature = "ffi")]
    {
        use markdev::ffi::{md_html_free, md_site_export};
        let out_ffi = scratch.0.join("site-ffi");
        let vault_s = vault.0.to_string_lossy();
        let out_s = out_ffi.to_string_lossy();
        let handle = unsafe {
            md_site_export(
                vault_s.as_ptr(),
                vault_s.len(),
                out_s.as_ptr(),
                out_s.len(),
                std::ptr::null(),
            )
        };
        assert!(!handle.is_null());
        unsafe { md_html_free(handle) };
        check(&read(&out_ffi.join("Home.html")));
    }
}

/// The configured site export reads its dialect from the same JSON options
/// object as everything else, so Export Studio can publish a plain folder as
/// strict GFM — or opt into detection — exactly as `md_site_export` can.
#[cfg(feature = "ffi")]
#[test]
fn ffi_configured_site_export_and_preview_honor_the_dialect_policy() {
    use markdev::ffi::{
        md_html_bytes, md_html_free, md_site_export_configured, md_site_preview_configured,
    };

    let scratch = Scratch::new("configured-dialect");
    let vault = Scratch(scratch.0.join("vault"));
    std::fs::create_dir_all(&vault.0).unwrap();
    vault.write("index.md", b"Keep ==hi== and %%hidden%%.\n");
    let vault_s = vault.0.to_string_lossy().into_owned();

    let export = |label: &str, config: &str| -> String {
        let out = scratch.0.join(label);
        let out_s = out.to_string_lossy().into_owned();
        let handle = unsafe {
            md_site_export_configured(
                vault_s.as_ptr(),
                vault_s.len(),
                out_s.as_ptr(),
                out_s.len(),
                config.as_ptr(),
                config.len(),
            )
        };
        assert!(!handle.is_null(), "{label}");
        unsafe { md_html_free(handle) };
        read(&out.join("index.html"))
    };
    let preview = |config: &str| -> String {
        let handle = unsafe {
            md_site_preview_configured(
                vault_s.as_ptr(),
                vault_s.len(),
                std::ptr::null(),
                0,
                config.as_ptr(),
                config.len(),
            )
        };
        assert!(!handle.is_null());
        let mut len = 0;
        let ptr = unsafe { md_html_bytes(handle, &mut len) };
        let html = std::str::from_utf8(unsafe { std::slice::from_raw_parts(ptr, len) })
            .unwrap()
            .to_owned();
        unsafe { md_html_free(handle) };
        html
    };

    let obsidian = export("default", "{}");
    assert!(obsidian.contains("<mark>hi</mark>"), "{obsidian}");

    let strict_config = r#"{"dialect_policy":{"mode":"explicit","extensions":0}}"#;
    let strict = export("strict", strict_config);
    assert!(!strict.contains("<mark>"), "{strict}");
    assert!(strict.contains("%%hidden%%"), "{strict}");
    let strict_preview = preview(strict_config);
    assert!(!strict_preview.contains("<mark>"), "{strict_preview}");
    assert!(strict_preview.contains("%%hidden%%"), "{strict_preview}");

    let detected = export("auto", r#"{"dialect_policy":{"mode":"auto_detect_vault"}}"#);
    assert!(
        !detected.contains("<mark>"),
        "no .obsidian here: {detected}"
    );
}

#[test]
fn site_pages_carry_accessible_tasks_and_footnotes() {
    let vault = Scratch::new("a11y-site");
    vault.write(".obsidian/app.json", b"{}");
    vault.write(
        "Notes.md",
        b"# Notes\n\n- [/] in flight\n- [-] dropped\n- [x] shipped\n\nSee claim[^1] and inline^[Inline detail].\n\n[^1]: First note.\n",
    );
    let out = vault.0.join("_site");
    export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();

    let page = read(&out.join("Notes.html"));
    assert!(page.contains("data-task=\"/\" aria-label=\"In progress: in flight\""));
    assert!(page.contains("data-task=\"-\" aria-label=\"Cancelled: dropped\""));
    assert_eq!(page.matches("checked=\"\"").count(), 1);
    for expected in [
        "role=\"doc-noteref\"",
        "<section class=\"footnotes\" role=\"doc-endnotes\" aria-label=\"Footnotes\">",
        "role=\"doc-backlink\"",
        "fn-markdev-inline-1",
        "@media (prefers-reduced-motion: reduce)",
    ] {
        assert!(page.contains(expected), "missing {expected}");
    }
}

#[test]
fn static_site_pages_emit_skip_link_focus_styles_and_accessible_search() {
    let vault = Scratch::new("site-a11y");
    vault.write("Home.md", b"# Home\n\nWelcome to [[Notes]].\n");
    vault.write("Notes.md", b"# Notes\n\n| A | B |\n|---|---|\n| 1 | 2 |\n");
    let out = vault.0.join("_site");

    let options = SiteExportOptions {
        navigation: true,
        search: true,
        backlinks: true,
        ..Default::default()
    };
    let report = export_site(&vault.0, &out, &options).expect("site export should succeed");
    assert_eq!(report.pages, 2);

    let home = read(&out.join("Home.html"));
    let skip_pos = home
        .find("<a class=\"site-skip-link\" href=\"#main-content\">Skip to main content</a>")
        .expect("skip link must be present");
    let header_pos = home
        .find("<header class=\"site-header\">")
        .expect("site header must be present");
    assert!(
        skip_pos < header_pos,
        "skip link must appear before <header class=\"site-header\">"
    );
    assert!(home.contains("<main id=\"main-content\" class=\"site-main\" tabindex=\"-1\">"));

    // Focus styles and print hiding for skip link.
    assert!(home.contains(".site-skip-link:focus, .site-skip-link:focus-visible"));
    assert!(home.contains(".site-brand:focus-visible"));
    assert!(home.contains(
        ".site-skip-link, .site-header, .site-nav, .site-search { display: none !important; }"
    ));

    // Search combobox, listbox, and polite live status region.
    assert!(home.contains("id=\"markdev-search-input\""));
    assert!(home.contains("role=\"combobox\""));
    assert!(home.contains("aria-controls=\"markdev-search-results\""));
    assert!(home.contains("aria-expanded=\"false\""));
    assert!(home.contains(
        "<div id=\"markdev-search-status\" class=\"sr-only\" role=\"status\" aria-live=\"polite\" aria-atomic=\"true\"></div>"
    ));
    assert!(home.contains(
        "<div id=\"markdev-search-results\" class=\"site-search-results\" role=\"listbox\" aria-label=\"Search results\" hidden></div>"
    ));

    // Search script supports ArrowDown, ArrowUp, Enter, Escape, aria-activedescendant, and status updates.
    let search_js = read(&out.join("search.js"));
    assert!(search_js.contains("markdev-search-status"));
    assert!(search_js.contains("aria-expanded"));
    assert!(search_js.contains("aria-activedescendant"));
    assert!(search_js.contains("aria-selected"));
    assert!(search_js.contains("role\", \"option\""));
    assert!(search_js.contains("ArrowDown"));
    assert!(search_js.contains("ArrowUp"));
    assert!(search_js.contains("Enter"));
    assert!(search_js.contains("Escape"));
    assert!(search_js.contains("\"use strict\";"));
    assert!(
        !search_js.contains("resultNodes"),
        "search.js must not reference undeclared resultNodes"
    );
}

fn find_js_runtime() -> PathBuf {
    use std::process::Command;

    if Command::new("node")
        .arg("--version")
        .output()
        .is_ok_and(|o| o.status.success())
    {
        return PathBuf::from("node");
    }

    let macos_jsc = Path::new(
        "/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc",
    );
    if macos_jsc.is_file() {
        return macos_jsc.to_path_buf();
    }

    if Command::new("jsc")
        .args(["-e", "1"])
        .output()
        .is_ok_and(|o| o.status.success())
    {
        return PathBuf::from("jsc");
    }

    panic!("expected `node` or macOS `jsc` to execute exported search.js");
}

#[test]
fn static_site_search_script_executes_and_handles_interactions() {
    use std::process::Command;

    let vault = Scratch::new("site-search-runtime");
    vault.write(
        "Home.md",
        b"# Home\n\nWelcome to the unique_alpha_note landing page.\n",
    );
    vault.write(
        "Guides/Keyboard.md",
        b"# Keyboard Navigation\n\nUse arrows and enter to navigate trio_match results.\n",
    );
    vault.write(
        "Guides/Shortcuts.md",
        b"# Shortcuts\n\nEscape dismisses trio_match search results.\n",
    );
    vault.write(
        "Reference/Accessibility.md",
        b"# Accessibility\n\nStatus announcements for trio_match queries.\n",
    );
    for i in 1..=15 {
        let name = format!("Archive/Note-{i:02}.md");
        let body = format!(
            "# Archive Note {i:02}\n\nShared truncation_batch_token entry number {i:02}.\n"
        );
        vault.write(&name, body.as_bytes());
    }

    let out = vault.0.join("_site");
    let options = SiteExportOptions {
        navigation: true,
        search: true,
        backlinks: false,
        ..Default::default()
    };
    let report = export_site(&vault.0, &out, &options).expect("site export should succeed");
    assert_eq!(report.pages, 19);

    let search_index_js = read(&out.join("search-index.js"));
    let search_index_json = read(&out.join("search-index.json"));
    let search_js = read(&out.join("search.js"));

    let harness = format!(
        r#"(function () {{
  "use strict";

  function assert(cond, msg) {{
    if (!cond) {{
      throw new Error("Assertion failed: " + msg);
    }}
  }}

  function assertEq(actual, expected, msg) {{
    if (actual !== expected) {{
      throw new Error(
        "Assertion failed (" + msg + "): expected " + JSON.stringify(expected) +
        ", got " + JSON.stringify(actual)
      );
    }}
  }}

  function isThenable(v) {{
    return v !== null && (typeof v === "object" || typeof v === "function") && typeof v.then === "function";
  }}

  function makeResolved(value) {{
    return {{
      then: function (onFulfilled) {{
        try {{
          var next = typeof onFulfilled === "function" ? onFulfilled(value) : value;
          return isThenable(next) ? next : makeResolved(next);
        }} catch (err) {{
          return makeRejected(err);
        }}
      }},
      catch: function () {{
        return this;
      }}
    }};
  }}

  function makeRejected(reason) {{
    return {{
      then: function () {{
        return this;
      }},
      catch: function (onRejected) {{
        try {{
          var next = typeof onRejected === "function" ? onRejected(reason) : reason;
          return isThenable(next) ? next : makeResolved(next);
        }} catch (err) {{
          return makeRejected(err);
        }}
      }}
    }};
  }}

  function createElement(tag) {{
    var attrs = Object.create(null);
    var listeners = Object.create(null);
    var children = [];
    var el = {{
      tagName: tag.toUpperCase(),
      id: "",
      className: "",
      textContent: "",
      value: "",
      hidden: false,
      parentNode: null,
      children: children,
      clickedCount: 0,
      blurredCount: 0,
      scrolledCount: 0,
      get firstChild() {{
        return children.length > 0 ? children[0] : null;
      }},
      appendChild: function (child) {{
        child.parentNode = el;
        children.push(child);
        return child;
      }},
      removeChild: function (child) {{
        var idx = children.indexOf(child);
        if (idx !== -1) {{
          children.splice(idx, 1);
          child.parentNode = null;
        }}
        return child;
      }},
      contains: function (target) {{
        var cur = target;
        while (cur) {{
          if (cur === el) return true;
          cur = cur.parentNode;
        }}
        return false;
      }},
      setAttribute: function (k, v) {{
        attrs[k] = String(v);
        if (k === "id") el.id = String(v);
      }},
      getAttribute: function (k) {{
        return Object.prototype.hasOwnProperty.call(attrs, k) ? attrs[k] : null;
      }},
      addEventListener: function (type, fn) {{
        if (!listeners[type]) listeners[type] = [];
        listeners[type].push(fn);
      }},
      dispatchEvent: function (type, ev) {{
        var list = listeners[type] || [];
        for (var i = 0; i < list.length; i++) {{
          list[i](ev || {{}});
        }}
      }},
      click: function () {{
        el.clickedCount += 1;
      }},
      blur: function () {{
        el.blurredCount += 1;
      }},
      scrollIntoView: function () {{
        el.scrolledCount += 1;
      }}
    }};
    return el;
  }}

  function createEnv(rootPrefix, fetchImpl) {{
    var input = createElement("input");
    input.id = "markdev-search-input";
    input.setAttribute("aria-expanded", "false");
    input.setAttribute("aria-activedescendant", "");

    var panel = createElement("div");
    panel.id = "markdev-search-results";
    panel.hidden = true;

    var status = createElement("div");
    status.id = "markdev-search-status";

    var body = createElement("body");
    body.setAttribute("data-site-root", rootPrefix);

    var outside = createElement("div");
    body.appendChild(outside);

    var docListeners = Object.create(null);
    var doc = {{
      body: body,
      getElementById: function (id) {{
        if (id === "markdev-search-input") return input;
        if (id === "markdev-search-results") return panel;
        if (id === "markdev-search-status") return status;
        return null;
      }},
      createElement: createElement,
      addEventListener: function (type, fn) {{
        if (!docListeners[type]) docListeners[type] = [];
        docListeners[type].push(fn);
      }},
      dispatchEvent: function (type, ev) {{
        var list = docListeners[type] || [];
        for (var i = 0; i < list.length; i++) {{
          list[i](ev || {{}});
        }}
      }}
    }};

    return {{
      window: {{}},
      document: doc,
      fetch: fetchImpl,
      input: input,
      panel: panel,
      status: status,
      outside: outside
    }};
  }}

  function dispatchKey(input, key) {{
    var prevented = false;
    input.dispatchEvent("keydown", {{
      key: key,
      preventDefault: function () {{
        prevented = true;
      }}
    }});
    return prevented;
  }}

  // Scenario 1: Preloaded search-index.js + full keyboard, dismissal, truncation, and empty-match flows.
  (function () {{
    var fetchCalls = 0;
    var env = createEnv("../", function () {{
      fetchCalls += 1;
      throw new Error("fetch should not be called when window.__MARKDEV_SEARCH_INDEX__ is present");
    }});
    var window = env.window;
    var document = env.document;
    var fetch = env.fetch;

    {search_index_js}
    {search_js}

    assert(Array.isArray(window.__MARKDEV_SEARCH_INDEX__), "search-index.js should populate window.__MARKDEV_SEARCH_INDEX__");

    // Single matching query.
    env.input.value = "unique_alpha_note";
    env.input.dispatchEvent("input");
    assertEq(fetchCalls, 0, "preloaded index should avoid fetch");
    assertEq(env.panel.hidden, false, "panel should unhide on match");
    assertEq(env.input.getAttribute("aria-expanded"), "true", "aria-expanded should be true");
    assertEq(env.panel.children.length, 1, "single match should render 1 option");
    assertEq(env.panel.children[0].getAttribute("role"), "option", "option role");
    assertEq(env.panel.children[0].getAttribute("href"), "../Home.html", "option href includes site root");
    assertEq(env.status.textContent, "1 matching note", "single match status");

    // Multi-match query + ArrowDown / ArrowUp wrap-around + Enter + Escape.
    env.input.value = "trio_match";
    env.input.dispatchEvent("input");
    assertEq(env.panel.hidden, false, "panel open for trio_match");
    assertEq(env.panel.children.length, 3, "trio_match renders 3 options");
    assertEq(env.status.textContent, "3 matching notes", "3 matches status");
    assertEq(env.input.getAttribute("aria-activedescendant"), "", "no active option initially");

    // ArrowUp from -1 wraps to last option (index 2).
    assertEq(dispatchKey(env.input, "ArrowUp"), true, "ArrowUp prevents default");
    assertEq(env.input.getAttribute("aria-activedescendant"), "markdev-search-option-2", "ArrowUp wraps to last");
    assertEq(env.panel.children[2].getAttribute("aria-selected"), "true", "option 2 selected");

    // ArrowDown from last option (index 2) wraps to option 0.
    assertEq(dispatchKey(env.input, "ArrowDown"), true, "ArrowDown prevents default");
    assertEq(env.input.getAttribute("aria-activedescendant"), "markdev-search-option-0", "ArrowDown wraps to 0");
    assertEq(env.panel.children[0].getAttribute("aria-selected"), "true", "option 0 selected");
    assertEq(env.panel.children[2].getAttribute("aria-selected"), "false", "option 2 deselected");
    assert(env.panel.children[0].scrolledCount >= 1, "active option scrolled into view");

    // ArrowDown advances to option 1, ArrowUp returns to option 0, ArrowUp wraps to option 2.
    dispatchKey(env.input, "ArrowDown");
    assertEq(env.input.getAttribute("aria-activedescendant"), "markdev-search-option-1", "ArrowDown to 1");
    dispatchKey(env.input, "ArrowUp");
    assertEq(env.input.getAttribute("aria-activedescendant"), "markdev-search-option-0", "ArrowUp to 0");
    dispatchKey(env.input, "ArrowUp");
    assertEq(env.input.getAttribute("aria-activedescendant"), "markdev-search-option-2", "ArrowUp wraps 0 -> 2");

    // Enter activates the selected option.
    assertEq(dispatchKey(env.input, "Enter"), true, "Enter prevents default when option active");
    assertEq(env.panel.children[2].clickedCount, 1, "Enter clicks active option");

    // Escape closes panel, clears status, resets active descendant, and blurs input.
    assertEq(dispatchKey(env.input, "Escape"), true, "Escape prevents default while open");
    assertEq(env.panel.hidden, true, "Escape hides panel");
    assertEq(env.input.getAttribute("aria-expanded"), "false", "Escape sets aria-expanded=false");
    assertEq(env.input.getAttribute("aria-activedescendant"), "", "Escape clears aria-activedescendant");
    assertEq(env.status.textContent, "", "Escape clears status");
    assertEq(env.input.blurredCount, 1, "Escape blurs input");

    // Re-open and test inside click vs input click vs outside click.
    env.input.value = "trio_match";
    env.input.dispatchEvent("input");
    assertEq(env.panel.hidden, false, "panel re-opened");
    env.document.dispatchEvent("click", {{ target: env.panel.children[0].children[0] }});
    assertEq(env.panel.hidden, false, "click inside panel keeps panel open");
    env.document.dispatchEvent("click", {{ target: env.input }});
    assertEq(env.panel.hidden, false, "click on input keeps panel open");
    env.document.dispatchEvent("click", {{ target: env.outside }});
    assertEq(env.panel.hidden, true, "outside click closes panel");
    assertEq(env.input.getAttribute("aria-expanded"), "false", "outside click sets aria-expanded=false");
    assertEq(env.status.textContent, "3 matching notes", "outside click preserves status");

    // 12-result truncation (15 matching notes).
    env.input.value = "truncation_batch_token";
    env.input.dispatchEvent("input");
    assertEq(env.panel.hidden, false, "panel open for truncation query");
    assertEq(env.panel.children.length, 12, "results truncated to 12 options");
    assertEq(env.status.textContent, "Showing 12 of 15 matching notes", "truncation announcement");

    // Non-matching query.
    env.input.value = "no_such_term_xyz_999";
    env.input.dispatchEvent("input");
    assertEq(env.panel.hidden, false, "panel open for empty state");
    assertEq(env.input.getAttribute("aria-expanded"), "true", "aria-expanded true for empty state");
    assertEq(env.panel.children.length, 1, "empty state renders 1 div");
    assertEq(env.panel.children[0].className, "site-search-empty", "empty state class");
    assertEq(env.panel.children[0].textContent, "No matching notes", "empty state text");
    assertEq(env.status.textContent, "No matching notes", "empty state status");

    // Whitespace query closes panel and clears status.
    env.input.value = "   ";
    env.input.dispatchEvent("input");
    assertEq(env.panel.hidden, true, "whitespace query hides panel");
    assertEq(env.input.getAttribute("aria-expanded"), "false", "whitespace query sets aria-expanded=false");
    assertEq(env.status.textContent, "", "whitespace query clears status");
  }})();

  // Scenario 2: fetch("search-index.json") fallback when window.__MARKDEV_SEARCH_INDEX__ is absent.
  (function () {{
    var requestedUrls = [];
    var indexData = {search_index_json};
    var env = createEnv("sub/", function (url) {{
      requestedUrls.push(url);
      return makeResolved({{
        ok: true,
        json: function () {{
          return makeResolved(indexData);
        }}
      }});
    }});
    var window = env.window;
    var document = env.document;
    var fetch = env.fetch;

    {search_js}

    env.input.value = "unique_alpha_note";
    env.input.dispatchEvent("input");
    assertEq(requestedUrls.length, 1, "fetch fallback should be invoked once");
    assertEq(requestedUrls[0], "sub/search-index.json", "fetch fallback URL");
    assertEq(env.panel.hidden, false, "fetch fallback unhides panel");
    assertEq(env.input.getAttribute("aria-expanded"), "true", "fetch fallback sets aria-expanded=true");
    assertEq(env.panel.children.length, 1, "fetch fallback renders match");
    assertEq(env.panel.children[0].getAttribute("href"), "sub/Home.html", "fetch fallback href");
    assertEq(env.status.textContent, "1 matching note", "fetch fallback status");
  }})();

  // Scenario 3: graceful fetch failure handling when window.__MARKDEV_SEARCH_INDEX__ is absent.
  (function () {{
    var requestedUrls = [];
    var env = createEnv("", function (url) {{
      requestedUrls.push(url);
      return makeRejected(new Error("offline"));
    }});
    var window = env.window;
    var document = env.document;
    var fetch = env.fetch;

    {search_js}

    env.input.value = "unique_alpha_note";
    env.input.dispatchEvent("input");
    assertEq(requestedUrls.length, 1, "fetch failure test invoked fetch");
    assertEq(requestedUrls[0], "search-index.json", "fetch failure URL");
    assertEq(env.panel.hidden, false, "fetch failure still renders empty state");
    assertEq(env.input.getAttribute("aria-expanded"), "true", "fetch failure sets aria-expanded=true");
    assertEq(env.panel.children.length, 1, "fetch failure renders empty div");
    assertEq(env.panel.children[0].textContent, "No matching notes", "fetch failure empty message");
    assertEq(env.status.textContent, "No matching notes", "fetch failure status");
  }})();
}})();
"#
    );

    let script_path = vault.0.join("run_search_test.js");
    std::fs::write(&script_path, harness.as_bytes()).expect("write JS test harness");

    let runtime = find_js_runtime();
    let output = Command::new(&runtime)
        .arg(&script_path)
        .output()
        .unwrap_or_else(|e| panic!("failed to run {}: {e}", runtime.display()));

    assert!(
        output.status.success(),
        "search.js runtime test failed with {}\nstdout:\n{}\nstderr:\n{}",
        runtime.display(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn vault_site_export_blocks_file_urls_backslash_paths_and_omits_file_from_csp() {
    let scratch = Scratch::new("site-url-policy");
    let vault = Scratch::new("vault-url-policy");
    vault.write(
        "Home.md",
        br"# Home

[Secret](file:///etc/passwd) ![Leak](file:///etc/passwd) ![Tracker](/\evil.com/tracker.png) [UNC](\\\\evil.com/share) [Mixed](\\/evil.com/x)
",
    );

    let out = scratch.0.join("site");
    let report = export_site(&vault.0, &out, &SiteExportOptions::default()).unwrap();
    assert_eq!(report.pages, 1);

    let home = read(&out.join("Home.html"));
    assert!(
        home.contains("img-src 'self' data:; media-src 'self' data:;"),
        "vault site CSP must omit file:: {home}"
    );
    assert!(
        !home.contains("file:"),
        "vault site must not emit file: URLs or CSP: {home}"
    );
    assert!(
        !home.contains("evil.com"),
        "vault site must rewrite backslash network-path URLs to #: {home}"
    );
    assert!(
        !home.contains("data-withheld-src"),
        "disallowed backslash URLs must not emit data-withheld-src: {home}"
    );
}
