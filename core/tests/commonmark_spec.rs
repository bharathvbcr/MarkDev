//! Official CommonMark 0.31.2 652-example specification corpus test suite.
//!
//! Runs completely offline against the vendored `spec.json` fixture across both
//! `markdev-md` (editor AST/range parser) and `markdev-html` (sanitized HTML
//! renderer).
//!
//! Under `SyntaxExtensions::commonmark()`, every example not listed in the
//! audited security/UX policy manifest below must match CommonMark 0.31.2 HTML
//! output (modulo HTML-equivalent `&quot;` vs `"` in text content per §1.2).
//! Conversely, every listed deviation is enforced bidirectionally: if a listed
//! example starts matching raw CommonMark unexpectedly, the test fails so the
//! manifest can never silently rot.

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;

use markdev::html::{render_fragment, DialectPolicy, ExportOptions, FileAccess, SyntaxExtensions};
use markdev::md::model::{BlockKind, SpanKind};
use markdev::md::{parse_checked_with_extensions, ParseError};
use serde::Deserialize;

const SPEC_JSON: &str = include_str!("fixtures/commonmark-0.31.2-spec.json");

#[derive(Debug, Deserialize)]
struct SpecExample {
    markdown: String,
    html: String,
    example: u16,
    section: String,
}

/// Intentional security and product UX deviations from raw CommonMark 0.31.2.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PolicyDeviation {
    /// Security policy (`core/crates/markdev-html/src/lib.rs:L1849`):
    /// `Event::Html` and `Event::InlineHtml` are always escaped as text and
    /// never passed through as executable raw HTML.
    RawHtmlEscaped,
    /// Security policy (`core/crates/markdev-html/src/url_policy.rs:L63-L89`):
    /// Empty destinations and unapproved URL schemes (e.g. `irc:`, `javascript:`,
    /// unknown schemes) are neutralized to `#`.
    UrlPolicyFiltered,
    /// Product UX policy (`core/crates/markdev-html/src/lib.rs:L1570-L1576`):
    /// Headings carry a deterministic `id="..."` slug and a trailing
    /// `<a class="anchor" href="#..." aria-label="Link to this section">#</a>`.
    HeadingAnchorLinks,
    /// Product UX policy (`core/crates/markdev-html/src/lib.rs`):
    /// Exported `<img>` elements include `loading="lazy"`.
    LazyImageLoading,
}

/// Audited policy manifest for CommonMark 0.31.2 examples under
/// `SyntaxExtensions::commonmark()`.
///
/// Additional intentional policies not triggered by `spec.json` inputs
/// (`remote_media=false` image withholding and `ParseError::InteriorNul` in
/// `core/crates/markdev-md/src/parse.rs:L298-L300`) are verified by dedicated
/// tests below.
fn policy_manifest() -> BTreeMap<u16, PolicyDeviation> {
    let mut map = BTreeMap::new();

    // Headings emit `id="..."` and `<a class="anchor" ...>#</a>`.
    const HEADING_ANCHORS: &[u16] = &[
        10, 59, 62, 66, 67, 68, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 86, 89, 90,
        91, 95, 96, 102, 103, 115, 141, 214, 215, 227, 228, 229, 230, 232, 300, 646, 647,
    ];
    for &ex in HEADING_ANCHORS {
        assert!(map
            .insert(ex, PolicyDeviation::HeadingAnchorLinks)
            .is_none());
    }

    // Images emit `loading="lazy"`.
    const LAZY_IMAGES: &[u16] = &[
        517, 520, 531, 572, 573, 574, 575, 576, 577, 578, 579, 580, 581, 582, 583, 584, 585, 586,
        587, 588, 589, 591,
    ];
    for &ex in LAZY_IMAGES {
        assert!(map.insert(ex, PolicyDeviation::LazyImageLoading).is_none());
    }

    // Empty or disallowed URL schemes are rewritten to `href="#"`.
    const URL_POLICY: &[u16] = &[200, 485, 486, 487, 500, 567, 596, 598, 599, 601];
    for &ex in URL_POLICY {
        assert!(map.insert(ex, PolicyDeviation::UrlPolicyFiltered).is_none());
    }

    // Raw HTML blocks and inline HTML tags are escaped as text.
    const RAW_HTML: &[u16] = &[
        21, 31, 148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159, 160, 161, 162, 163,
        164, 165, 166, 167, 168, 169, 170, 171, 172, 173, 174, 175, 176, 177, 178, 179, 180, 181,
        182, 183, 184, 185, 186, 187, 188, 189, 190, 191, 201, 308, 309, 344, 475, 476, 477, 491,
        494, 524, 536, 613, 614, 615, 616, 617, 623, 625, 626, 627, 628, 629, 630, 631, 642, 643,
    ];
    for &ex in RAW_HTML {
        assert!(map.insert(ex, PolicyDeviation::RawHtmlEscaped).is_none());
    }

    map
}

fn load_spec() -> Vec<SpecExample> {
    let examples: Vec<SpecExample> =
        serde_json::from_str(SPEC_JSON).expect("vendored CommonMark 0.31.2 spec.json must parse");
    assert_eq!(
        examples.len(),
        652,
        "CommonMark 0.31.2 spec must contain exactly 652 examples"
    );
    examples
}

fn commonmark_options() -> ExportOptions<'static> {
    ExportOptions {
        file_access: FileAccess::None,
        dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::commonmark()),
        ..Default::default()
    }
}

fn strict_gfm_options() -> ExportOptions<'static> {
    ExportOptions {
        file_access: FileAccess::None,
        dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::strict_gfm()),
        ..Default::default()
    }
}

/// Normalizes `&quot;` to `"` in HTML text nodes only (leaving attribute values
/// untouched). CommonMark 0.31.2 §1.2 treats `"` and `&quot;` as equivalent in
/// HTML text content; `pulldown-cmark` emits literal `"` outside attributes.
fn normalize_text_quotes(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let mut in_tag = false;
    let bytes = html.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'<' {
            in_tag = true;
            out.push('<');
            i += 1;
        } else if bytes[i] == b'>' {
            in_tag = false;
            out.push('>');
            i += 1;
        } else if !in_tag && html[i..].starts_with("&quot;") {
            out.push('"');
            i += 6;
        } else {
            let ch = html[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    out
}

/// Removes MarkDev's heading `id="..."` attribute and trailing anchor link so
/// heading examples can be compared against raw CommonMark output.
fn strip_heading_anchors(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let bytes = html.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if html[i..].starts_with("<h")
            && bytes.get(i + 2).is_some_and(|b| (b'1'..=b'6').contains(b))
            && html[i + 3..].starts_with(" id=\"")
        {
            out.push_str(&html[i..i + 3]);
            if let Some(close) = html[i + 8..].find("\">") {
                out.push('>');
                i = i + 8 + close + 2;
                continue;
            }
        }
        const ANCHOR_PREFIX: &str = "<a class=\"anchor\" href=\"#";
        const ANCHOR_END: &str = "\">#</a>";
        if html[i..].starts_with(ANCHOR_PREFIX) {
            if let Some(end) = html[i + ANCHOR_PREFIX.len()..].find(ANCHOR_END) {
                let candidate = &html[i + ANCHOR_PREFIX.len()..i + ANCHOR_PREFIX.len() + end];
                if candidate.contains("\" aria-label=\"") {
                    i = i + ANCHOR_PREFIX.len() + end + ANCHOR_END.len();
                    continue;
                }
            }
        }
        let ch = html[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn strip_lazy_image_loading(html: &str) -> String {
    html.replace(" loading=\"lazy\" />", " />")
}

/// Normalizes MarkDev's accessible `<pre tabindex="0">` code blocks back to raw
/// CommonMark `<pre>` (including the list-item newline emitted before native
/// `Tag::CodeBlock` events). The emitter and the shared `a11y`
/// post-processor both mark `<pre>` keyboard-scrollable; this undoes either.
fn strip_focusable_pre(html: &str) -> String {
    html.replace("<li><pre tabindex=\"0\">", "<li>\n<pre>")
        .replace("<pre tabindex=\"0\">", "<pre>")
}

/// Decodes minimal HTML attribute entities used in CommonMark `href` values
/// so `url_policy::classify_url` inspects the real destination string.
fn decode_attr_entities(val: &str) -> String {
    val.replace("&amp;", "&")
        .replace("&quot;", "\"")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}

/// Applies MarkDev's canonical `url_policy::classify_url` to every `<a href="...">`
/// in CommonMark's expected HTML, neutralizing disallowed or empty destinations
/// to `href="#"` while leaving every surrounding tag, attribute, and text intact.
fn normalize_expected_url_policy(exp_html: &str) -> String {
    // The spec runs render with `FileAccess::None`, so expected links follow
    // the same export policy: `file:` is refused there like any disallowed URL.
    let link_policy = markdev::html::ExportSecurityPolicy::from_export_options(
        &commonmark_options(),
        false,
    );
    let mut out = String::with_capacity(exp_html.len());
    let mut rest = exp_html;
    while let Some(pos) = rest.find("<a href=\"") {
        out.push_str(&rest[..pos + 9]);
        let after = &rest[pos + 9..];
        let Some(end_quote) = after.find('"') else {
            out.push_str(after);
            return out;
        };
        let raw_href = &after[..end_quote];
        let decoded = decode_attr_entities(raw_href);
        if link_policy.allows_link(&decoded) {
            out.push_str(raw_href);
        } else {
            out.push('#');
        }
        out.push('"');
        rest = &after[end_quote + 1..];
    }
    out.push_str(rest);
    out
}

/// Escapes raw HTML characters (`&`, `<`, `>`) as MarkDev's closed-CSP text
/// renderer does (after `normalize_text_quotes` normalizes `&quot;` in text).
fn escape_raw_html_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            other => out.push(other),
        }
    }
    out
}

/// Deterministically transforms CommonMark's expected HTML by escaping only the
/// raw HTML tokens (`Event::Html` / `Event::InlineHtml`) present in `markdown`,
/// preserving all surrounding Markdown-generated tags, attributes, and text for
/// exact equality comparison.
fn normalize_expected_raw_html(markdown: &str, exp_html: &str) -> String {
    use pulldown_cmark::{Event, Options, Parser};

    let mut tokens: Vec<String> = Vec::new();
    for event in Parser::new_ext(markdown, Options::empty()) {
        if let Event::Html(raw) | Event::InlineHtml(raw) = event {
            tokens.push(raw.into_string());
        }
    }

    let mut out = String::with_capacity(exp_html.len() + 64);
    let mut cursor = 0usize;
    for token in &tokens {
        if token.is_empty() {
            continue;
        }
        let Some(rel) = exp_html[cursor..].find(token.as_str()) else {
            // Leave remainder untouched so the exact equality assertion surfaces
            // any mismatch immediately.
            break;
        };
        out.push_str(&exp_html[cursor..cursor + rel]);
        // `pulldown_cmark::html` emits a newline after `<li>` before block-level
        // `Event::Html`, but not before `Event::Text`. Because MarkDev converts
        // `Event::Html` into `Event::Text`, that single newline is absent.
        if out.ends_with("<li>\n") && token.starts_with('<') && token.ends_with('\n') {
            out.pop();
        }
        out.push_str(&escape_raw_html_text(token));
        cursor += rel + token.len();
    }
    out.push_str(&exp_html[cursor..]);
    out
}

#[test]
fn commonmark_0_31_2_corpus_all_652_examples() {
    let examples = load_spec();
    let manifest = policy_manifest();
    let opts = commonmark_options();

    let mut unexpected_diffs = Vec::new();
    let mut stale_deviations = Vec::new();
    let mut direct_pass = 0usize;
    let mut policy_dev_count = 0usize;

    for ex in &examples {
        // 1. Validate `markdev-md` parses every example cleanly with valid UTF-16 ranges.
        let parsed = parse_checked_with_extensions(&ex.markdown, SyntaxExtensions::commonmark())
            .unwrap_or_else(|err| {
                panic!(
                    "markdev-md failed on CommonMark example {} [{}]: {err:?}\nMD: {:?}",
                    ex.example, ex.section, ex.markdown
                )
            });
        let utf16_len = ex.markdown.encode_utf16().count() as u32;
        for b in &parsed.blocks {
            assert!(
                b.start <= b.end && b.end <= utf16_len,
                "ex {}: block range {}..{} exceeds utf16_len {}",
                ex.example,
                b.start,
                b.end,
                utf16_len
            );
        }
        for s in &parsed.spans {
            assert!(
                s.start <= s.end && s.end <= utf16_len,
                "ex {}: span range {}..{} exceeds utf16_len {}",
                ex.example,
                s.start,
                s.end,
                utf16_len
            );
        }
        for m in &parsed.markers {
            assert!(
                m.start <= m.end && m.end <= utf16_len,
                "ex {}: marker range {}..{} exceeds utf16_len {}",
                ex.example,
                m.start,
                m.end,
                utf16_len
            );
        }

        // 2. Validate `markdev-html` against CommonMark 0.31.2 expected HTML.
        let got = render_fragment(&ex.markdown, &opts)
            .unwrap_or_else(|err| {
                panic!(
                    "markdev-html failed on CommonMark example {} [{}]: {err:?}",
                    ex.example, ex.section
                )
            })
            .html;

        let norm_exp = normalize_text_quotes(&ex.html);
        let norm_got = strip_focusable_pre(&normalize_text_quotes(&got));

        match manifest.get(&ex.example).copied() {
            None => {
                if norm_got != norm_exp {
                    unexpected_diffs.push(format!(
                        "ex {} [{}]:\n  MD : {:?}\n  EXP: {:?}\n  GOT: {:?}",
                        ex.example, ex.section, ex.markdown, ex.html, got
                    ));
                } else {
                    direct_pass += 1;
                }
            }
            Some(policy) => {
                if norm_got == norm_exp {
                    stale_deviations.push(format!(
                        "ex {} [{}] listed as {policy:?} now matches CommonMark directly",
                        ex.example, ex.section
                    ));
                    continue;
                }
                policy_dev_count += 1;
                match policy {
                    PolicyDeviation::HeadingAnchorLinks => {
                        let stripped = strip_heading_anchors(&norm_got);
                        if stripped != norm_exp {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (HeadingAnchorLinks) still diverges after stripping anchors:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, norm_exp, stripped
                            ));
                        }
                    }
                    PolicyDeviation::LazyImageLoading => {
                        let stripped = strip_lazy_image_loading(&norm_got);
                        if stripped != norm_exp {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (LazyImageLoading) still diverges after stripping loading=\"lazy\":\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, norm_exp, stripped
                            ));
                        }
                    }
                    PolicyDeviation::UrlPolicyFiltered => {
                        let expected = normalize_expected_url_policy(&norm_exp);
                        let stripped = strip_lazy_image_loading(&strip_heading_anchors(&norm_got));
                        if stripped != expected {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (UrlPolicyFiltered) diverges from exact normalized HTML:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, expected, stripped
                            ));
                        }
                    }
                    PolicyDeviation::RawHtmlEscaped => {
                        let expected = normalize_expected_raw_html(&ex.markdown, &norm_exp);
                        let stripped = strip_lazy_image_loading(&strip_heading_anchors(&norm_got));
                        if stripped != expected {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (RawHtmlEscaped) diverges from exact normalized HTML:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, expected, stripped
                            ));
                        }
                    }
                }
            }
        }
    }

    assert!(
        stale_deviations.is_empty(),
        "Stale policy manifest entries ({}):\n{}",
        stale_deviations.len(),
        stale_deviations.join("\n")
    );
    assert!(
        unexpected_diffs.is_empty(),
        "Unexpected CommonMark 0.31.2 divergences ({}):\n{}",
        unexpected_diffs.len(),
        unexpected_diffs.join("\n")
    );
    assert_eq!(direct_pass + policy_dev_count, examples.len());

    if let Ok(dir) = std::env::var("MARKDEV_SPEC_RESULTS_DIR") {
        let dir_path = PathBuf::from(dir);
        let _ = fs::create_dir_all(&dir_path);
        let summary = format!(
            "{{\n  \"spec\": \"commonmark-0.31.2\",\n  \"total\": {},\n  \"pass\": {},\n  \"policy_deviation\": {},\n  \"xfail\": 0\n}}\n",
            examples.len(),
            direct_pass,
            policy_dev_count
        );
        fs::write(dir_path.join("commonmark-0.31.2.json"), summary)
            .expect("writing CommonMark 0.31.2 spec summary JSON must succeed");
    }
}

#[test]
fn intentional_security_policies_outside_spec_json_remain_enforced() {
    // 1. `ParseError::InteriorNul` in `markdev-md` (core/crates/markdev-md/src/parse.rs:L298-L300).
    let nul_err = parse_checked_with_extensions("a\0b", SyntaxExtensions::commonmark());
    assert_eq!(nul_err, Err(ParseError::InteriorNul));

    // 2. `remote_media=false` withholds remote image src and records `data-withheld-src`.
    let withheld = render_fragment(
        "![logo](https://example.com/logo.png)",
        &ExportOptions {
            remote_media: false,
            file_access: FileAccess::None,
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::commonmark()),
            ..Default::default()
        },
    )
    .unwrap()
    .html;
    assert!(
        withheld.contains("src=\"#\"")
            && withheld.contains("data-withheld-src=\"https://example.com/logo.png\""),
        "remote_media=false must withhold remote image src: {withheld}"
    );

    // 3. `javascript:` URLs are always neutralized in `commonmark()` mode.
    let js_link = render_fragment("[click](javascript:alert(1))", &commonmark_options())
        .unwrap()
        .html;
    assert_eq!(js_link, "<p><a href=\"#\">click</a></p>\n");
}

#[test]
fn commonmark_has_zero_extension_leaks() {
    let opts = commonmark_options();

    // §2.4: Backslash escapes `\[\\\]` must not be hijacked by delimited math.
    let escaped_brackets = render_fragment("\\[\\\\\\]\n", &opts).unwrap().html;
    assert_eq!(escaped_brackets, "<p>[\\]</p>\n");
    let parsed_brackets =
        parse_checked_with_extensions("\\[\\\\\\]\n", SyntaxExtensions::commonmark()).unwrap();
    assert!(!parsed_brackets
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::MathBlock as u16));
    assert!(!parsed_brackets
        .spans
        .iter()
        .any(|s| s.kind == SpanKind::InlineMath as u16));

    // §4.1: Leading `---` dividers must render as `<hr />`, not YAML frontmatter.
    let dividers = render_fragment("---\nfoo\n---\n", &opts).unwrap().html;
    assert_eq!(
        strip_heading_anchors(&dividers),
        "<hr />\n<h2>foo</h2>\n",
        "leading --- must not be consumed as YAML frontmatter: {dividers}"
    );
    let parsed_dividers =
        parse_checked_with_extensions("---\nfoo\n---\n", SyntaxExtensions::commonmark()).unwrap();
    assert!(!parsed_dividers
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::Frontmatter as u16));

    // §4.7: `[^1]` link references must stay normal links, not footnotes.
    let ref_link = render_fragment("[^1]: /url\n\n[^1]\n", &opts).unwrap().html;
    assert_eq!(ref_link, "<p><a href=\"/url\">^1</a></p>\n");
    let parsed_ref =
        parse_checked_with_extensions("[^1]: /url\n\n[^1]\n", SyntaxExtensions::commonmark())
            .unwrap();
    assert!(!parsed_ref
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::FootnoteDefinition as u16));
    assert!(!parsed_ref
        .spans
        .iter()
        .any(|s| s.kind == SpanKind::FootnoteReference as u16));

    // §4.8: Colon continuation lines must stay paragraphs, not definition lists.
    let colon_cont = render_fragment("Term\n: continuation\n", &opts)
        .unwrap()
        .html;
    assert_eq!(colon_cont, "<p>Term\n: continuation</p>\n");
    let parsed_colon =
        parse_checked_with_extensions("Term\n: continuation\n", SyntaxExtensions::commonmark())
            .unwrap();
    assert!(!parsed_colon
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::DefinitionList as u16));

    // §6.4: `.mp4` and `.pdf` image syntax must render as `<img>`, not `<video>` or PDF link.
    let media_imgs = render_fragment("![clip](demo.mp4)\n\n![doc](spec.pdf)\n", &opts)
        .unwrap()
        .html;
    assert!(
        media_imgs.contains("<img src=\"demo.mp4\" alt=\"clip\"")
            && media_imgs.contains("<img src=\"spec.pdf\" alt=\"doc\"")
            && !media_imgs.contains("<video")
            && !media_imgs.contains("pdf-embed"),
        "commonmark must not rewrite .mp4/.pdf images: {media_imgs}"
    );

    // §6.7: `$x$` prose must remain literal text, not inline math.
    let dollar_prose = render_fragment("Price is $x$ and $y$.\n", &opts)
        .unwrap()
        .html;
    assert_eq!(dollar_prose, "<p>Price is $x$ and $y$.</p>\n");
    let parsed_dollar =
        parse_checked_with_extensions("Price is $x$ and $y$.\n", SyntaxExtensions::commonmark())
            .unwrap();
    assert!(!parsed_dollar
        .spans
        .iter()
        .any(|s| s.kind == SpanKind::InlineMath as u16));

    // GFM §6.9: bare URLs and email addresses must stay plain text in pure CommonMark.
    let bare = "Visit www.example.com, https://example.org/docs, or team@example.com.\n";
    let bare_html = render_fragment(bare, &opts).unwrap().html;
    assert_eq!(
        bare_html,
        "<p>Visit www.example.com, https://example.org/docs, or team@example.com.</p>\n"
    );
    let parsed_bare = parse_checked_with_extensions(bare, SyntaxExtensions::commonmark()).unwrap();
    assert!(!parsed_bare
        .spans
        .iter()
        .any(|s| s.kind == SpanKind::Link as u16));
}

/// `strict_gfm()` renders footnotes and YAML frontmatter, as GitHub does: a
/// README that opens with frontmatter must not come back as a rule and a
/// setext heading. Math is opt-in there (`| SyntaxExtensions::MATH`), and
/// definition lists and media embeds are not GitHub's, so all three stay
/// literal here as in CommonMark.
#[test]
fn strict_gfm_renders_what_github_renders() {
    let opts = strict_gfm_options();

    let readme = "---\ntitle: MarkDev\n---\n# MarkDev\n";
    let html = render_fragment(readme, &opts).unwrap().html;
    assert!(
        !html.contains("<hr"),
        "frontmatter must not render as a rule: {html}"
    );
    assert!(
        !html.contains("title: MarkDev"),
        "frontmatter must not render as text: {html}"
    );
    let parsed = parse_checked_with_extensions(readme, SyntaxExtensions::strict_gfm()).unwrap();
    assert!(parsed
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::Frontmatter as u16));

    let footnote = "Claim.[^1]\n\n[^1]: Source.\n";
    let html = render_fragment(footnote, &opts).unwrap().html;
    assert!(html.contains("footnote"), "footnotes must render: {html}");
    let parsed = parse_checked_with_extensions(footnote, SyntaxExtensions::strict_gfm()).unwrap();
    assert!(parsed
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::FootnoteDefinition as u16));
    assert!(parsed
        .spans
        .iter()
        .any(|s| s.kind == SpanKind::FootnoteReference as u16));

    let math = "Energy is $E = mc^2$.\n";
    let parsed = parse_checked_with_extensions(math, SyntaxExtensions::strict_gfm()).unwrap();
    assert!(!parsed
        .spans
        .iter()
        .any(|s| s.kind == SpanKind::InlineMath as u16));
    let parsed = parse_checked_with_extensions(
        math,
        SyntaxExtensions::strict_gfm() | SyntaxExtensions::MATH,
    )
    .unwrap();
    assert!(parsed
        .spans
        .iter()
        .any(|s| s.kind == SpanKind::InlineMath as u16));

    let colon_cont = render_fragment("Term\n: continuation\n", &opts)
        .unwrap()
        .html;
    assert_eq!(colon_cont, "<p>Term\n: continuation</p>\n");
    let media_imgs = render_fragment("![clip](demo.mp4)\n", &opts).unwrap().html;
    assert!(
        media_imgs.contains("<img src=\"demo.mp4\"") && !media_imgs.contains("<video"),
        "strict_gfm must not rewrite .mp4 images: {media_imgs}"
    );
}

#[test]
fn link_reference_definition_scanner_supports_section_4_7_multiline_and_escapes() {
    let cases: &[(&str, &str, &str)] = &[
        // CommonMark §4.7 Example 193: leading spaces + multiline destination & title
        (
            "Example 193",
            "   [foo]: \n      /url  \n           'the title'  \n\n[foo]\n",
            "   [foo]: \n      /url  \n           'the title'  \n",
        ),
        // CommonMark §4.7 Example 194: escaped `\]` in label, no space after `:`, parens in title
        (
            "Example 194",
            "[Foo*bar\\]]:my_(url) 'title (with parens)'\n\n[Foo*bar\\]]\n",
            "[Foo*bar\\]]:my_(url) 'title (with parens)'\n",
        ),
        // CommonMark §4.7 Example 196: multiline title without blank lines
        (
            "Example 196",
            "[foo]: /url '\ntitle\nline1\nline2\n'\n\n[foo]\n",
            "[foo]: /url '\ntitle\nline1\nline2\n'\n",
        ),
        // CommonMark §4.7 Example 202: backslash-escaped closing quote in title
        (
            "Example 202",
            "[foo]: /url\\bar\\*baz \"foo\\\"bar\\baz\"\n\n[foo]\n",
            "[foo]: /url\\bar\\*baz \"foo\\\"bar\\baz\"\n",
        ),
        // CommonMark §4.7 Example 208: multiline label
        ("Example 208", "[\nfoo\n]: /url\nbar\n", "[\nfoo\n]: /url\n"),
        // CommonMark §4.7 Example 210: trailing non-whitespace on next-line title falls back to dest line
        (
            "Example 210",
            "[foo]: /url\n\"title\" ok\n",
            "[foo]: /url\n",
        ),
    ];

    for &(label, source, expected_slice) in cases {
        let parsed = parse_checked_with_extensions(source, SyntaxExtensions::commonmark()).unwrap();
        let defs: Vec<_> = parsed
            .blocks
            .iter()
            .filter(|b| b.kind == BlockKind::LinkReferenceDefinition as u16)
            .collect();
        assert_eq!(
            defs.len(),
            1,
            "{label}: expected 1 LinkReferenceDefinition, got {defs:?} for {source:?}"
        );
        let units: Vec<u16> = source.encode_utf16().collect();
        let actual_slice =
            String::from_utf16_lossy(&units[defs[0].start as usize..defs[0].end as usize]);
        assert_eq!(
            actual_slice, expected_slice,
            "{label}: UTF-16 range mismatch"
        );
    }

    // Invalid §4.7 definitions must NOT emit LinkReferenceDefinition blocks.
    let invalid_cases = [
        // Example 197: blank line inside multiline title
        "[foo]: /url 'title\n\nwith blank line'\n\n[foo]\n",
        // Example 201: missing whitespace between destination and title
        "[foo]: <bar>(baz)\n\n[foo]\n",
        // Example 209: trailing non-whitespace after same-line title
        "[foo]: /url \"title\" ok\n",
    ];
    for source in invalid_cases {
        let parsed = parse_checked_with_extensions(source, SyntaxExtensions::commonmark()).unwrap();
        assert!(
            !parsed
                .blocks
                .iter()
                .any(|b| b.kind == BlockKind::LinkReferenceDefinition as u16),
            "invalid definition must not emit LinkReferenceDefinition: {source:?}"
        );
    }
}

/// A backslash may escape any character inside a link label, including one
/// that is more than one byte long. The scanner once stepped over the escaped
/// character a single byte at a time and then sliced the source on the byte it
/// landed on — the middle of the character — which panicked. Across the FFI
/// that is an abort, from a note line as ordinary as `[\é]: /url`.
#[test]
fn link_reference_labels_with_escaped_multibyte_characters_do_not_panic() {
    let labels = [
        "\\é",
        "\\中文",
        "a\\😀b",
        "\\e\u{301}",
        "\\ß\\ü",
        "\\\u{a0}x",
    ];
    for label in labels {
        let source = format!("[{label}]: /url\n\n[{label}]\n");
        for extensions in [
            SyntaxExtensions::commonmark(),
            SyntaxExtensions::strict_gfm(),
            SyntaxExtensions::obsidian_vault(),
        ] {
            let parsed = parse_checked_with_extensions(&source, extensions).unwrap();
            let defs: Vec<_> = parsed
                .blocks
                .iter()
                .filter(|b| b.kind == BlockKind::LinkReferenceDefinition as u16)
                .collect();
            assert_eq!(defs.len(), 1, "{source:?}: {defs:?}");
            let units: Vec<u16> = source.encode_utf16().collect();
            let slice =
                String::from_utf16_lossy(&units[defs[0].start as usize..defs[0].end as usize]);
            assert_eq!(slice, format!("[{label}]: /url\n"), "{source:?}");
        }
        let html = render_fragment(&source, &commonmark_options())
            .unwrap()
            .html;
        assert!(html.contains("href=\"/url\""), "{source:?}: {html}");
    }

    // Generated label-shaped lines over a multibyte-heavy alphabet: whatever
    // the scanner decides, it must decide it without panicking.
    let alphabet = [
        "[", "]", "\\", ":", " ", "\n", "é", "中", "😀", "\u{301}", "a", "/", "\"", "(", ")", "<",
        ">",
    ];
    let mut state: u64 = 0x9e37_79b9_7f4a_7c15;
    for _ in 0..3000 {
        let mut source = String::from("[");
        for _ in 0..12 {
            state = state
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            source.push_str(alphabet[(state >> 33) as usize % alphabet.len()]);
        }
        source.push_str("]: /url\n");
        parse_checked_with_extensions(&source, SyntaxExtensions::obsidian_vault()).unwrap();
        parse_checked_with_extensions(&source, SyntaxExtensions::commonmark()).unwrap();
        render_fragment(&source, &commonmark_options()).unwrap();
    }
}
