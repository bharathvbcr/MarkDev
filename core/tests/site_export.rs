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
fn root_index_markdown_is_preserved_and_listing_moves_to_directory() {
    let vault = Scratch::new("root-index");
    vault.write(
        "index.md",
        b"---\ntitle: My Digital Garden\ndescription: Personal notes & essays\nsite_url: https://notes.example.com/\n---\n\n# Welcome Home\n\nCustom landing page.\n",
    );
    vault.write(
        "Home.md",
        b"---\ndescription: Quick overview\n---\n\n# Home\n",
    );
    vault.write("Guides/Start Here.md", b"# Start Here\n");
    let out = vault.0.join("_site");

    let report = export_site(&vault.0, &out).unwrap();
    assert_eq!(report.pages, 3);
    assert_eq!(report.index, out.join("index.html"));

    let index_html = read(&out.join("index.html"));
    assert!(
        index_html.contains("Custom landing page."),
        "authored index.md must not be overwritten"
    );
    assert!(index_html.contains("<title>My Digital Garden</title>"));
    assert!(
        index_html.contains("<meta name=\"description\" content=\"Personal notes &amp; essays\">")
    );
    assert!(index_html.contains("<link rel=\"canonical\" href=\"https://notes.example.com/\">"));
    assert!(
        index_html.contains("<meta property=\"og:url\" content=\"https://notes.example.com/\">")
    );
    assert!(index_html.contains("<meta property=\"og:type\" content=\"website\">"));

    let directory_html = read(&out.join("directory.html"));
    assert!(directory_html.contains("href=\"Home.html\""));
    assert!(directory_html.contains("href=\"Guides/Start%20Here.html\""));
    assert!(directory_html
        .contains("<link rel=\"canonical\" href=\"https://notes.example.com/directory.html\">"));

    let home_html = read(&out.join("Home.html"));
    assert!(
        home_html.contains("<link rel=\"canonical\" href=\"https://notes.example.com/Home.html\">")
    );
    assert!(home_html
        .contains("<meta property=\"og:url\" content=\"https://notes.example.com/Home.html\">"));
    assert!(home_html.contains("<meta name=\"description\" content=\"Quick overview\">"));

    let robots = read(&out.join("robots.txt"));
    assert!(robots.contains("User-agent: *"));
    assert!(robots.contains("Allow: /"));
    assert!(robots.contains("Sitemap: https://notes.example.com/sitemap.xml"));

    let llms = read(&out.join("llms.txt"));
    assert!(llms.contains("# My Digital Garden"));
    assert!(llms.contains("> Personal notes & essays"));
    assert!(llms.contains("https://notes.example.com/Home.html"));
    assert!(llms.contains("https://notes.example.com/directory.html"));

    let sitemap = read(&out.join("sitemap.xml"));
    assert!(sitemap.starts_with("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"));
    assert!(sitemap.contains("<loc>https://notes.example.com/</loc>"));
    assert!(sitemap.contains("<loc>https://notes.example.com/Home.html</loc>"));
    assert!(sitemap.contains("<loc>https://notes.example.com/Guides/Start%20Here.html</loc>"));
    assert!(sitemap.contains("<loc>https://notes.example.com/directory.html</loc>"));

    let leftovers = std::fs::read_dir(&out)
        .unwrap()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
        .count();
    assert_eq!(leftovers, 0);
}

#[test]
fn export_site_with_options_emits_sitemap_and_canonical_urls_without_root_index() {
    let vault = Scratch::new("with-options");
    vault.write("Note.md", b"# Note\n\nBody.");
    let out = vault.0.join("site");

    let report = export_site_with_options(
        &vault.0,
        &out,
        &SiteExportOptions {
            base_url: Some("https://docs.example.com/vault/"),
        },
    )
    .unwrap();
    assert_eq!(report.pages, 1);
    assert_eq!(report.index, out.join("index.html"));
    assert!(!out.join("directory.html").exists());

    let note_html = read(&out.join("Note.html"));
    assert!(note_html
        .contains("<link rel=\"canonical\" href=\"https://docs.example.com/vault/Note.html\">"));
    assert!(note_html.contains(
        "<meta property=\"og:url\" content=\"https://docs.example.com/vault/Note.html\">"
    ));

    let index_html = read(&out.join("index.html"));
    assert!(
        index_html.contains("<link rel=\"canonical\" href=\"https://docs.example.com/vault/\">")
    );

    let sitemap = read(&out.join("sitemap.xml"));
    assert!(sitemap.contains("<loc>https://docs.example.com/vault/</loc>"));
    assert!(sitemap.contains("<loc>https://docs.example.com/vault/Note.html</loc>"));

    let robots = read(&out.join("robots.txt"));
    assert!(robots.contains("Sitemap: https://docs.example.com/vault/sitemap.xml"));
}

#[test]
fn site_export_without_valid_base_url_omits_sitemap_and_relative_canonicals() {
    let vault = Scratch::new("no-base-url");
    vault.write(
        "index.markdown",
        b"---\nsite_url: javascript:alert(1)\n---\n\n# Authored Index\n",
    );
    vault.write("Note.md", b"# Note\n");
    let out = vault.0.join("site");

    let report = export_site(&vault.0, &out).unwrap();
    assert_eq!(report.index, out.join("index.html"));
    assert!(out.join("directory.html").is_file());
    assert!(out.join("robots.txt").is_file());
    assert!(out.join("llms.txt").is_file());
    assert!(
        !out.join("sitemap.xml").exists(),
        "sitemap.xml must not be written without a valid HTTP(S) base_url"
    );

    let robots = read(&out.join("robots.txt"));
    assert!(!robots.contains("Sitemap:"));

    let index_html = read(&out.join("index.html"));
    assert!(index_html.contains("Authored Index"));
    assert!(!index_html.contains("rel=\"canonical\""));
    assert!(!index_html.contains("property=\"og:url\""));
    assert!(!index_html.contains("javascript:"));

    let note_html = read(&out.join("Note.html"));
    assert!(!note_html.contains("rel=\"canonical\""));
    assert!(!note_html.contains("property=\"og:url\""));
}
