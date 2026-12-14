//! Whole-vault export as a linked static site.

use std::path::{Path, PathBuf};

use markdev::site::{export_site, export_site_with_options, SiteExportError, SiteExportOptions};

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

    let report = export_site(&vault.0, &out).unwrap();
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
        export_site(&vault.0, &vault.0),
        Err(SiteExportError::OutputIsVault)
    );
}

#[test]
fn a_second_export_replaces_pages_in_place() {
    let vault = Scratch::new("again");
    vault.write("Note.md", b"First");
    let out = vault.0.join("site");
    export_site(&vault.0, &out).unwrap();
    vault.write("Note.md", b"Second");
    let report = export_site(&vault.0, &out).unwrap();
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
    let report = export_site(&vault.0, &out).unwrap();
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
    let report = export_site(&vault.0, &out).unwrap();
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
            "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src 'self' data: file:; media-src 'self' data: file:; style-src 'unsafe-inline'; font-src data:; object-src 'none'; base-uri 'none'; form-action 'none'\">"
        ),
        "wrapper must include full document CSP meta tag: {wrapper}"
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
    let report = export_site(&vault.0, &out).unwrap();
    assert_eq!(report.pages, 1);

    let html = read(&out.join("Architecture.html"));
    assert!(html.contains("<figure class=\"mermaid-diagram\" data-mermaid-kind=\"sequence\">"));
    assert!(html.contains("<svg xmlns=\"http://www.w3.org/2000/svg\""));
    assert!(html.contains("<details class=\"mermaid-source\">"));
    assert!(html.contains("default-src 'none'"));
    assert!(!html.to_ascii_lowercase().contains("<script"));
}

#[test]
fn user_authored_index_md_is_preserved_and_listing_moves_to_all_notes() {
    let vault = Scratch::new("user-index");
    vault.write("index.md", b"# Welcome Home\n\nCustom landing page.\n");
    vault.write("Guide.md", b"# Guide\n\nDetails.\n");
    let out = vault.0.join("_site");

    let report = export_site(&vault.0, &out).unwrap();
    assert_eq!(report.pages, 2);
    assert_eq!(report.index, out.join("index.html"));

    let home = read(&out.join("index.html"));
    assert!(
        home.contains("Custom landing page."),
        "user index.md must be preserved at output/index.html: {home}"
    );

    let listing_path = out.join("all-notes.html");
    assert!(
        listing_path.exists(),
        "generated directory listing must be written to output/all-notes.html"
    );
    let listing = read(&listing_path);
    assert!(listing.contains("href=\"index.html\""));
    assert!(listing.contains("href=\"Guide.html\""));
}

#[test]
fn site_export_copies_pdf_audio_and_video_attachments_and_keeps_links_inside_output() {
    let scratch = Scratch::new("site-assets");
    let outside = scratch.0.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    let outside_pdf = outside.join("secret.pdf");
    std::fs::write(&outside_pdf, b"%PDF-1.4 SECRET-OUTSIDE").unwrap();

    let vault_dir = scratch.0.join("vault");
    std::fs::create_dir_all(&vault_dir).unwrap();
    let vault = Scratch(vault_dir);
    vault.write(".obsidian/app.json", b"{}");
    vault.write("docs/spec.pdf", b"%PDF-1.4 INSIDE-SPEC");
    vault.write("media/clip.mp3", b"ID3-AUDIO-BYTES");
    vault.write("media/demo.mp4", b"FTYP-VIDEO-BYTES");
    vault.write(
        "Home.md",
        b"# Media\n\n![[spec.pdf]]\n\n![[clip.mp3]]\n\n![[demo.mp4]]\n\n[Read Spec](docs/spec.pdf)\n",
    );
    vault.write(
        "Sub/Nested.md",
        b"# Nested\n\n![[spec.pdf]]\n\n![[clip.mp3]]\n\n![[demo.mp4]]\n",
    );

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        symlink(&outside_pdf, vault.0.join("docs/escaping.pdf")).unwrap();
    }

    let out = scratch.0.join("site");
    let report = export_site(&vault.0, &out).unwrap();
    assert_eq!(report.pages, 2);

    // Copied attachments exist inside output/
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
    // Symlink escaping the vault MUST NOT be copied
    assert!(
        !out.join("docs/escaping.pdf").exists(),
        "symlink escaping vault must not be copied into output"
    );

    let home = read(&out.join("Home.html"));
    assert!(
        home.contains("href=\"docs/spec.pdf\""),
        "Home PDF link: {home}"
    );
    assert!(
        home.contains("src=\"media/clip.mp3\""),
        "Home audio embed: {home}"
    );
    assert!(
        home.contains("src=\"media/demo.mp4\""),
        "Home video embed: {home}"
    );
    assert!(
        !home.contains("../vault/"),
        "Home links must stay inside output/: {home}"
    );

    let nested = read(&out.join("Sub/Nested.html"));
    assert!(
        nested.contains("href=\"../docs/spec.pdf\""),
        "Nested PDF link: {nested}"
    );
    assert!(
        nested.contains("src=\"../media/clip.mp3\""),
        "Nested audio embed: {nested}"
    );
    assert!(
        nested.contains("src=\"../media/demo.mp4\""),
        "Nested video embed: {nested}"
    );
    assert!(
        !nested.contains("../../vault/"),
        "Nested links must stay inside output/: {nested}"
    );
}

#[test]
fn site_export_with_remote_media_updates_csp_and_keeps_remote_urls() {
    let scratch = Scratch::new("site-remote-media");
    let vault = Scratch::new("vault-remote-media");
    vault.write("Home.md", b"![Badge](https://example.com/status.svg)\n");

    let out = scratch.0.join("site");
    let report =
        export_site_with_options(&vault.0, &out, &SiteExportOptions { remote_media: true })
            .unwrap();
    assert_eq!(report.pages, 1);

    let home = read(&out.join("Home.html"));
    assert!(home.contains("img-src 'self' data: file: http: https:;"));
    assert!(home.contains("media-src 'self' data: file: http: https:;"));
    assert!(home.contains("src=\"https://example.com/status.svg\""));
}
