//! Whole-vault export as a linked static site.

use std::path::{Path, PathBuf};

use markdev::site::{export_site, SiteExportError};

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
fn manifest_preserves_root_index_emits_crawlers_and_excludes_noindex() {
    let vault = Scratch::new("manifest");
    vault.write(
        "markdev.site.toml",
        br#"
# Vault publishing manifest
site_url = "https://notes.example.com/"
title = "Field Notes"
description = "Published research vault"
index_strategy = "preserve_root"
robots_policy = "allow"
emit_llms_full = true
"#,
    );
    vault.write(
        "index.md",
        b"---\ntitle: \"Welcome & Overview\"\ndescription: \"Start here for <notes>\"\nog_image: https://notes.example.com/og.png\n---\n# Welcome\n\nAuthored root page.\n",
    );
    vault.write(
        "Guides/Getting Started.md",
        b"---\ndescription: Quick start guide\n---\n# Getting Started\n\nHello world.\n",
    );
    vault.write(
        "Drafts/Secret.md",
        b"---\ntitle: Internal Draft\nnoindex: true\n---\n# Secret\n\nDo not index.\n",
    );
    let out = vault.0.join("_site");

    let report = export_site(&vault.0, &out).unwrap();
    assert_eq!(report.pages, 3);
    assert!(report.skipped.is_empty());
    assert_eq!(
        report.crawler_files,
        vec!["robots.txt", "sitemap.xml", "llms.txt", "llms-full.txt"]
    );
    assert_eq!(report.index, out.canonicalize().unwrap().join("index.html"));
    assert_eq!(
        report.directory,
        Some(out.canonicalize().unwrap().join("directory.html"))
    );

    // Authored index.md is preserved at index.html and NOT overwritten by the listing.
    let index_html = read(&out.join("index.html"));
    assert!(index_html.contains("Authored root page."));
    assert!(index_html.contains("<title>Welcome &amp; Overview</title>"));
    assert!(
        index_html.contains("<meta name=\"description\" content=\"Start here for &lt;notes&gt;\">")
    );
    assert!(index_html.contains("<link rel=\"canonical\" href=\"https://notes.example.com/\">"));
    assert!(
        index_html.contains("<meta property=\"og:url\" content=\"https://notes.example.com/\">")
    );
    assert!(index_html
        .contains("<meta property=\"og:image\" content=\"https://notes.example.com/og.png\">"));
    assert!(index_html.contains("default-src 'none'"));

    // Generated directory listing moved to directory.html.
    let directory_html = read(&out.join("directory.html"));
    assert!(directory_html.contains("Field Notes"));
    assert!(directory_html.contains("Guides/Getting%20Started.html"));

    // Draft page gets robots noindex tag.
    let draft_html = read(&out.join("Drafts/Secret.html"));
    assert!(draft_html.contains("<meta name=\"robots\" content=\"noindex, nofollow\">"));

    // robots.txt honors allow policy and points to sitemap.xml.
    let robots = read(&out.join("robots.txt"));
    assert!(robots.contains("User-agent: *\nAllow: /"));
    assert!(robots.contains("Sitemap: https://notes.example.com/sitemap.xml"));

    // sitemap.xml includes public pages and excludes noindex pages.
    let sitemap = read(&out.join("sitemap.xml"));
    assert!(sitemap.contains("<loc>https://notes.example.com/</loc>"));
    assert!(sitemap.contains("<loc>https://notes.example.com/Guides/Getting%20Started.html</loc>"));
    assert!(sitemap.contains("<loc>https://notes.example.com/directory.html</loc>"));
    assert!(!sitemap.contains("Drafts/Secret.html"));

    // llms.txt and llms-full.txt include public pages and exclude noindex pages.
    let llms = read(&out.join("llms.txt"));
    assert!(llms.contains("# Field Notes"));
    assert!(llms.contains("> Published research vault"));
    assert!(llms.contains("https://notes.example.com/Guides/Getting%20Started.html"));
    assert!(!llms.contains("Secret"));

    let llms_full = read(&out.join("llms-full.txt"));
    assert!(llms_full.contains("Authored root page."));
    assert!(llms_full.contains("Hello world."));
    assert!(!llms_full.contains("Do not index."));
}

#[test]
fn directory_strategy_and_disallow_robots_override_manifest() {
    let vault = Scratch::new("override");
    vault.write(
        "markdev.site.toml",
        b"site_url = \"https://prod.example.com\"\nindex_strategy = \"preserve_root\"\nrobots_policy = \"allow\"\n",
    );
    vault.write("index.md", b"# Authored Home\n");
    vault.write("Note.md", b"# Note\n");
    let out = vault.0.join("site");

    let config = markdev::site::SiteExportConfig {
        site_url: Some("https://staging.example.com".to_owned()),
        index_strategy: Some(markdev::site::IndexStrategy::Directory),
        robots_policy: Some(markdev::site::RobotsPolicy::Disallow),
        emit_llms_full: Some(false),
        ..Default::default()
    };
    let report = markdev::site::export_site_with_config(&vault.0, &out, &config).unwrap();
    assert!(report.directory.is_none());
    assert!(!out.join("directory.html").exists());
    assert!(!out.join("llms-full.txt").exists());
    assert_eq!(
        report.crawler_files,
        vec!["robots.txt", "sitemap.xml", "llms.txt"]
    );

    let index_html = read(&out.join("index.html"));
    assert!(index_html.contains("Note.html"));
    assert!(!index_html.contains("Authored Home"));

    let robots = read(&out.join("robots.txt"));
    assert_eq!(robots, "User-agent: *\nDisallow: /\n");

    let sitemap = read(&out.join("sitemap.xml"));
    assert!(sitemap.contains("https://staging.example.com/Note.html"));
    assert!(!sitemap.contains("prod.example.com"));
}

#[test]
fn invalid_site_url_and_escaping_manifest_symlink_are_rejected() {
    let scratch = Scratch::new("bad-manifest");
    let outside = scratch.0.join("outside.toml");
    std::fs::write(&outside, b"title = \"Outside\"\n").unwrap();

    let vault_dir = scratch.0.join("vault");
    std::fs::create_dir_all(&vault_dir).unwrap();
    let vault = Scratch(vault_dir);
    vault.write("Note.md", b"Hello");
    vault.write("markdev.site.toml", b"site_url = \"javascript:alert(1)\"\n");

    let out = scratch.0.join("site");
    let err = export_site(&vault.0, &out).unwrap_err();
    assert!(matches!(err, SiteExportError::InvalidConfig(_)), "{err:?}");

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;
        std::fs::remove_file(vault.0.join("markdev.site.toml")).unwrap();
        symlink(&outside, vault.0.join("markdev.site.toml")).unwrap();
        let err = export_site(&vault.0, &out).unwrap_err();
        assert!(matches!(err, SiteExportError::InvalidConfig(_)), "{err:?}");
    }
}

#[test]
fn llms_full_respects_size_budget() {
    let vault = Scratch::new("llms-budget");
    let big_body = "x".repeat(4096);
    vault.write("A.md", format!("# A\n\n{big_body}").as_bytes());
    vault.write("B.md", format!("# B\n\n{big_body}").as_bytes());
    let out = vault.0.join("site");

    let config = markdev::site::SiteExportConfig {
        emit_llms_full: Some(true),
        max_llms_full_bytes: Some(512),
        ..Default::default()
    };
    markdev::site::export_site_with_config(&vault.0, &out, &config).unwrap();
    let llms_full = read(&out.join("llms-full.txt"));
    assert!(
        llms_full.len() <= 512,
        "llms-full.txt exceeded budget: {} bytes",
        llms_full.len()
    );
    assert!(llms_full.contains("Truncated"));
}

#[cfg(feature = "ffi")]
#[test]
fn ffi_md_site_export_with_config_applies_options_and_reports_crawlers() {
    let vault = Scratch::new("ffi-config");
    vault.write("index.md", b"# Home\n");
    vault.write("Note.md", b"# Note\n");
    let out = vault.0.join("site");

    let vault_str = vault.0.to_string_lossy().into_owned();
    let out_str = out.to_string_lossy().into_owned();
    let config_json = r#"{"site_url":"https://docs.example.org","emit_llms_full":true,"index_strategy":"preserve_root"}"#;

    let handle = unsafe {
        markdev::ffi::md_site_export_with_config(
            vault_str.as_ptr(),
            vault_str.len(),
            out_str.as_ptr(),
            out_str.len(),
            config_json.as_ptr(),
            config_json.len(),
        )
    };
    assert!(!handle.is_null());
    let mut len = 0usize;
    let ptr = unsafe { markdev::ffi::md_html_bytes(handle, &mut len) };
    let payload = unsafe { std::slice::from_raw_parts(ptr, len) };
    let json: serde_json::Value = serde_json::from_slice(payload).unwrap();
    unsafe { markdev::ffi::md_html_free(handle) };

    assert_eq!(json["pages"], 2);
    assert_eq!(
        json["crawler_files"],
        serde_json::json!(["robots.txt", "sitemap.xml", "llms.txt", "llms-full.txt"])
    );
    assert!(json["directory"]
        .as_str()
        .unwrap()
        .ends_with("directory.html"));

    // Invalid JSON config returns an error payload rather than crashing.
    let bad_json = "{not valid json";
    let bad_handle = unsafe {
        markdev::ffi::md_site_export_with_config(
            vault_str.as_ptr(),
            vault_str.len(),
            out_str.as_ptr(),
            out_str.len(),
            bad_json.as_ptr(),
            bad_json.len(),
        )
    };
    assert!(!bad_handle.is_null());
    let mut bad_len = 0usize;
    let bad_ptr = unsafe { markdev::ffi::md_html_bytes(bad_handle, &mut bad_len) };
    let bad_payload = unsafe { std::slice::from_raw_parts(bad_ptr, bad_len) };
    let bad_val: serde_json::Value = serde_json::from_slice(bad_payload).unwrap();
    unsafe { markdev::ffi::md_html_free(bad_handle) };
    assert!(bad_val["error"].as_str().is_some());
}
