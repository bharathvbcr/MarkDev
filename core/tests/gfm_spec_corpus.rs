//! GFM 0.29-gfm conformance test suite (all 672 official spec examples) and
//! `ammonia` HTML5 sanitization / security verification for `strict_gfm` mode.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use markdev::html::{
    render_document_with_options, render_fragment, render_gfm_spec_raw,
    render_gfm_spec_with_extensions, DialectPolicy, ExportOptions, FileAccess, SyntaxExtensions,
};
use serde::Deserialize;

#[derive(Debug, Deserialize)]
struct GfmSpecExample {
    example: usize,
    section: String,
    extensions: Vec<String>,
    markdown: String,
    html: String,
}

fn load_spec_examples() -> Vec<GfmSpecExample> {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/gfm-0.29-spec.json");
    let raw = fs::read_to_string(&fixture)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", fixture.display()));
    let examples: Vec<GfmSpecExample> =
        serde_json::from_str(&raw).expect("valid GFM 0.29-gfm JSON fixture");
    assert_eq!(
        examples.len(),
        672,
        "GFM 0.29-gfm spec fixture must contain all 672 examples"
    );
    examples
}

fn strict_gfm_options<'a>() -> ExportOptions<'a> {
    ExportOptions {
        dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::strict_gfm()),
        ..Default::default()
    }
}

struct Scratch(PathBuf);

impl Scratch {
    fn new(label: &str) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "markdev-gfm-corpus-{label}-{}-{n}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn write(&self, rel: &str, bytes: &[u8]) -> PathBuf {
        let path = self.0.join(rel);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(&path, bytes).unwrap();
        path
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

const PNG_1X1: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
];

/// Runs all 672 official GFM 0.29-gfm examples against the `comrak` GFM
/// engine and asserts 100% verbatim conformance on every GFM extension section
/// (§4.10 Tables, §5.3 Task list items, §6.5 Strikethrough, §6.9 Autolinks,
/// §6.11 Disallowed Raw HTML) and overall corpus conformance.
#[test]
fn gfm_0_29_spec_corpus_passes_all_672_examples() {
    let examples = load_spec_examples();
    let mut extension_failures = Vec::new();
    let mut core_failures = Vec::new();

    for ex in &examples {
        let actual = if ex.extensions.is_empty() {
            render_gfm_spec_with_extensions(&ex.markdown, &[])
        } else {
            // Every GFM extension example must pass with ALL GFM extensions
            // enabled simultaneously (as in `strict_gfm` mode).
            render_gfm_spec_raw(&ex.markdown)
        };
        if actual != ex.html {
            let entry = format!(
                "Example {} [{}] (extensions: {:?})\n  input:    {:?}\n  expected: {:?}\n  actual:   {:?}",
                ex.example, ex.section, ex.extensions, ex.markdown, ex.html, actual
            );
            if ex.extensions.is_empty() {
                core_failures.push(entry);
            } else {
                extension_failures.push(entry);
            }
        }
    }

    assert!(
        extension_failures.is_empty(),
        "GFM extension examples failed ({}):\n{}",
        extension_failures.len(),
        extension_failures.join("\n\n")
    );
    assert!(
        core_failures.is_empty(),
        "CommonMark/GFM core examples failed ({}):\n{}",
        core_failures.len(),
        core_failures.join("\n\n")
    );
}

/// Verifies `ammonia` sanitization in `strict_gfm` mode blocks all 9 GFM §6.11
/// disallowed tags, all `on*` event handlers, inline `style`, active URL
/// schemes, and mXSS/parser-differential payloads.
#[test]
fn strict_gfm_ammonia_blocks_xss_disallowed_tags_and_active_urls() {
    let payloads = [
        "<script>alert(1)</script>",
        "<SCRIPT>alert(2)</SCRIPT>",
        "<style>body { background: red; }</style>",
        "<iframe src=\"https://evil.example\"></iframe>",
        "<title>spoof</title>",
        "<textarea>spoof</textarea>",
        "<xmp><script>x</script></xmp>",
        "<noembed>x</noembed>",
        "<noframes>x</noframes>",
        "<plaintext>x",
        "<img src=\"x\" onerror=\"alert(1)\">",
        "<a href=\"javascript:alert(1)\">click</a>",
        "<a href=\"JaVaScRiPt:alert(1)\">click</a>",
        "<a href=\" \tjava\nscript:alert(1)\">click</a>",
        "<a href=\"data:text/html,<script>alert(1)</script>\">data</a>",
        "<a href=\"file://evil.example/share/pwn\">smb</a>",
        "<div style=\"position:fixed;inset:0;background:red\">overlay</div>",
        "<svg><script>alert(1)</script></svg>",
        "<input type=\"password\" name=\"pw\">",
        "[js](javascript:alert(1))",
        "![img](javascript:alert(1))",
    ];

    for payload in payloads {
        let frag = render_fragment(payload, &strict_gfm_options()).expect("render succeeds");
        let lower = frag.html.to_ascii_lowercase();
        for forbidden in [
            "<script",
            "<style",
            "<iframe",
            "<title",
            "<textarea",
            "<xmp",
            "<noembed",
            "<noframes",
            "<plaintext",
            "<svg",
            "<input",
            "onerror=",
            "onclick=",
            "style=",
            "javascript:",
            "data:text/html",
            "file://evil.example",
        ] {
            assert!(
                !lower.contains(forbidden),
                "payload {payload:?} leaked {forbidden:?} in: {}",
                frag.html
            );
        }
    }
}

/// Verifies safe GitHub README HTML chrome renders cleanly (not escaped as
/// text) for MarkDev/README.md, GitPulse/README.md, and GitPulse/wiki/Home.md.
#[test]
fn strict_gfm_renders_safe_github_readme_html_cleanly() {
    // 1. MarkDev/README.md:L1-L3
    let markdev_readme_header = "\
<p align=\"center\">
  <img src=\"docs/assets/logo.png\" alt=\"MarkDev Logo\" width=\"128\" height=\"128\" />
</p>
";
    let md_frag =
        render_fragment(markdev_readme_header, &strict_gfm_options()).expect("render succeeds");
    assert!(
        md_frag.html.contains("<p align=\"center\">"),
        "{}",
        md_frag.html
    );
    assert!(md_frag.html.contains("<img "), "{}", md_frag.html);
    assert!(
        md_frag.html.contains("alt=\"MarkDev Logo\""),
        "{}",
        md_frag.html
    );
    assert!(md_frag.html.contains("width=\"128\""), "{}", md_frag.html);
    assert!(md_frag.html.contains("height=\"128\""), "{}", md_frag.html);
    assert!(!md_frag.html.contains("&lt;p align"), "{}", md_frag.html);

    // 2. GitPulse/README.md:L3-L14 (with remote_media: false withholding)
    let gitpulse_readme_header = "\
<p align=\"center\">
  <a href=\"https://waylode.vbcr.dev/\"><img src=\"https://img.shields.io/badge/website-waylode.vbcr.dev-38BDF8\" alt=\"Website\"></a>
  <a href=\"LICENSE\"><img src=\"https://img.shields.io/badge/license-MIT-blue.svg\" alt=\"License\"></a>
</p>

<p align=\"center\"><sub>Tested on macOS.</sub></p>
";
    let gp_frag =
        render_fragment(gitpulse_readme_header, &strict_gfm_options()).expect("render succeeds");
    assert!(
        gp_frag.html.contains("<p align=\"center\">"),
        "{}",
        gp_frag.html
    );
    assert!(
        gp_frag
            .html
            .contains("<a href=\"https://waylode.vbcr.dev/\">"),
        "{}",
        gp_frag.html
    );
    assert!(
        gp_frag.html.contains("<a href=\"LICENSE\">"),
        "{}",
        gp_frag.html
    );
    assert!(
        gp_frag.html.contains("<sub>Tested on macOS.</sub>"),
        "{}",
        gp_frag.html
    );
    // Remote badges in raw HTML must STILL be withheld when remote_media is false!
    assert!(
        !gp_frag.html.contains(" src=\"https://img.shields.io"),
        "{}",
        gp_frag.html
    );
    assert!(
        gp_frag.html.contains(
            "data-withheld-src=\"https://img.shields.io/badge/website-waylode.vbcr.dev-38BDF8\""
        ),
        "{}",
        gp_frag.html
    );

    // 3. GitPulse/wiki/Home.md:L72 (<kbd> elements)
    let wiki_line = "The **terminal dock** (<kbd>Ctrl</kbd>+<kbd>`</kbd>) is not a view.";
    let wiki_frag = render_fragment(wiki_line, &strict_gfm_options()).expect("render succeeds");
    assert!(
        wiki_frag.html.contains("<kbd>Ctrl</kbd>"),
        "{}",
        wiki_frag.html
    );
    assert!(
        wiki_frag.html.contains("<kbd>`</kbd>"),
        "{}",
        wiki_frag.html
    );
    assert!(
        !wiki_frag.html.contains("&lt;kbd&gt;"),
        "{}",
        wiki_frag.html
    );
}

/// Verifies `strict_gfm` preserves Fragment::headings, Fragment::frontmatter,
/// GFM §6.9 autolinks, §4.10 tables, §5.3 task lists, syntax highlighting,
/// MathML, Mermaid, closed CSP, FileAccess::Vault confinement, and
/// remote_media: false withholding.
#[test]
fn strict_gfm_preserves_fragment_contracts_media_and_features() {
    let scratch = Scratch::new("vault-gfm");
    let repo = scratch.0.join("repo");
    fs::create_dir_all(repo.join("docs")).unwrap();
    scratch.write("repo/docs/inside.png", PNG_1X1);
    scratch.write("secret.png", PNG_1X1);

    let source = "\
---
title: \"GFM Repo\"
tags: [a, b]
---

# Intro

## Intro

Visit https://example.com and www.github.com.

| Left | Right |
| :--- | ----: |
| 1 | 2 |

- [x] Done
- [ ] Todo

![in](inside.png)
![out](../../secret.png)
![remote](https://example.com/beacon.png)
<img src=\"inside.png\" alt=\"Raw HTML local\" />

```rust
fn main() {}
```

```mermaid
flowchart LR
    A --> B
```

$$x^2$$
";

    let frag = render_fragment(
        source,
        &ExportOptions {
            asset_base: Some(&repo.join("docs")),
            vault_root: Some(&repo),
            file_access: FileAccess::Vault,
            remote_media: false,
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::strict_gfm()),
            ..Default::default()
        },
    )
    .expect("render succeeds");

    // Frontmatter extracted and omitted from HTML
    assert_eq!(
        frag.frontmatter.as_deref(),
        Some("title: \"GFM Repo\"\ntags: [a, b]\n")
    );
    assert!(!frag.html.contains("title: \"GFM Repo\""), "{}", frag.html);

    // Headings and unique IDs match HTML
    assert_eq!(frag.headings.len(), 2);
    assert_eq!(frag.headings[0].id, "intro");
    assert_eq!(frag.headings[1].id, "intro-1");
    assert!(
        frag.html
            .contains("<h1 id=\"intro\">Intro<a class=\"anchor\" href=\"#intro\""),
        "{}",
        frag.html
    );
    assert!(
        frag.html
            .contains("<h2 id=\"intro-1\">Intro<a class=\"anchor\" href=\"#intro-1\""),
        "{}",
        frag.html
    );

    // GFM §6.9 autolinks
    assert!(
        frag.html
            .contains("<a href=\"https://example.com\">https://example.com</a>"),
        "{}",
        frag.html
    );
    assert!(
        frag.html
            .contains("<a href=\"http://www.github.com\">www.github.com</a>"),
        "{}",
        frag.html
    );

    // GFM §4.10 tables with alignment
    assert!(
        frag.html.contains("<th align=\"left\">Left</th>"),
        "{}",
        frag.html
    );
    assert!(
        frag.html.contains("<th align=\"right\">Right</th>"),
        "{}",
        frag.html
    );

    // GFM §5.3 task lists
    assert_eq!(
        frag.html.matches("type=\"checkbox\"").count(),
        2,
        "{}",
        frag.html
    );

    // Vault-confined image embedding (both Markdown and raw HTML inside.png embedded; ../../secret.png NOT embedded)
    assert_eq!(
        frag.html.matches("src=\"data:image/png;base64,").count(),
        2,
        "{}",
        frag.html
    );
    assert!(
        frag.html.contains("src=\"../../secret.png\""),
        "{}",
        frag.html
    );

    // Remote media withheld
    assert!(
        !frag
            .html
            .contains(" src=\"https://example.com/beacon.png\""),
        "{}",
        frag.html
    );
    assert!(
        frag.html
            .contains("data-withheld-src=\"https://example.com/beacon.png\""),
        "{}",
        frag.html
    );

    // Syntax highlighting (when highlight feature is enabled)
    #[cfg(feature = "highlight")]
    assert!(
        frag.html.contains("<span class=\"hl-keyword\">fn</span>"),
        "{}",
        frag.html
    );

    // Mermaid SVG (when mermaid feature is enabled)
    #[cfg(feature = "mermaid")]
    assert!(frag.html.contains("<svg"), "{}", frag.html);

    // MathML (when mathml feature is enabled)
    #[cfg(feature = "mathml")]
    assert!(frag.html.contains("<math"), "{}", frag.html);

    // Standalone document preserves closed CSP
    let doc = render_document_with_options(source, "Doc", &strict_gfm_options())
        .expect("document render succeeds");
    assert!(doc.contains("default-src 'none'"));
    assert!(doc.contains("object-src 'none'"));
    assert!(doc.contains("base-uri 'none'"));
    assert!(doc.contains("form-action 'none'"));
}
