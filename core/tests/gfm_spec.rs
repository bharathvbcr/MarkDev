//! Official GitHub Flavored Markdown (GFM) 0.29 672-example specification
//! corpus test suite.
//!
//! Runs completely offline against the vendored `gfm-0.29-spec.json` fixture
//! across both `markdev-md` (editor AST/range parser) and `markdev-html`
//! (sanitized HTML renderer) under `SyntaxExtensions::strict_gfm()`.
//!
//! Every example not listed in the audited policy-deviation manifest below must
//! match GFM 0.29 HTML output directly (modulo HTML-equivalent `&quot;` vs `"`
//! in text content). Conversely, every listed deviation is enforced
//! bidirectionally: if a listed example starts matching raw GFM unexpectedly,
//! the test fails so the manifest can never silently rot.

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;

use markdev::html::{render_fragment, DialectPolicy, ExportOptions, FileAccess, SyntaxExtensions};
use markdev::md::model::SpanKind;
use markdev::md::{options_for, parse_checked_with_extensions};
use serde::Deserialize;

const SPEC_JSON: &str = include_str!("fixtures/gfm-0.29-spec.json");

#[derive(Debug, Deserialize)]
struct SpecExample {
    markdown: String,
    html: String,
    example: u16,
    section: String,
    #[serde(default)]
    extensions: Vec<String>,
}

/// Intentional MarkDev security, accessibility, and dialect policy deviations
/// from raw GFM 0.29 HTML output under `SyntaxExtensions::strict_gfm()`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PolicyDeviation {
    /// Security policy: `Event::Html` and `Event::InlineHtml` are always
    /// escaped as text (strictly stronger than GFM §6.11 tagfilter).
    RawHtmlEscaped,
    /// Security policy: empty destinations and unapproved URL schemes (e.g.
    /// `irc:`, `ftp:`, unknown schemes) are neutralized to `#` or left
    /// unlinked (`ftp://` bare autolinks in GFM §6.9).
    UrlPolicyFiltered,
    /// Product UX policy: headings carry a deterministic `id="..."` slug and a
    /// trailing `<a class="anchor" href="#..." aria-label="Link to this section">#</a>`.
    HeadingAnchorLinks,
    /// Product UX policy: exported `<img>` elements include `loading="lazy"`.
    LazyImageLoading,
    /// Accessibility UX policy (GFM §5.3): task list checkboxes are wrapped in
    /// `<label class="task-item"><input disabled="" type="checkbox" .../>...</label>`.
    AccessibleTaskCheckboxes,
    /// GFM §4.10 / `pulldown-cmark` table HTML formatting (`style="text-align: ..."`
    /// instead of `align="..."`, compact inter-tag whitespace, and empty `<tbody>`).
    TableHtmlConventions,
    /// GFM §6.9 extended autolinks active in `strict_gfm()` on examples from
    /// CommonMark §6.7 (`Autolinks`) where GFM 0.29 spec ran without the
    /// `autolink` extension enabled.
    ExtendedAutolinkInCommonMarkSection,
    /// `strict_gfm()` enables YAML frontmatter (`---`) to match GitHub.com
    /// README rendering (GFM 0.29 Example 66 opens with `---\nFoo\n---\n`).
    GitHubFrontmatter,
    /// CommonMark 0.31.2 vs GFM 0.29 (based on CommonMark 0.29) emphasis rule
    /// updates implemented by `pulldown-cmark` 0.13.6.
    CommonMark031Evolution,
}

fn policy_manifest() -> BTreeMap<u16, PolicyDeviation> {
    let mut map = BTreeMap::new();

    const HEADING_ANCHORS: &[u16] = &[
        10, 29, 32, 36, 37, 38, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 56, 59, 60,
        61, 65, 72, 73, 85, 111, 183, 184, 197, 206, 207, 208, 210, 278, 666, 667,
    ];
    for &ex in HEADING_ANCHORS {
        assert!(map
            .insert(ex, PolicyDeviation::HeadingAnchorLinks)
            .is_none());
    }

    const LAZY_IMAGES: &[u16] = &[
        525, 528, 539, 580, 581, 582, 583, 584, 585, 586, 587, 588, 589, 590, 591, 592, 593, 594,
        595, 596, 597, 599,
    ];
    for &ex in LAZY_IMAGES {
        assert!(map.insert(ex, PolicyDeviation::LazyImageLoading).is_none());
    }

    // CommonMark URL policy cases + GFM §6.9 ex 628 (`ftp://` disallowed by url_policy).
    const URL_POLICY: &[u16] = &[169, 495, 496, 508, 575, 604, 606, 607, 609, 628];
    for &ex in URL_POLICY {
        assert!(map.insert(ex, PolicyDeviation::UrlPolicyFiltered).is_none());
    }

    // Raw HTML blocks/inline tags + GFM §6.11 ex 652 (MarkDev escapes all raw HTML).
    const RAW_HTML: &[u16] = &[
        118, 119, 120, 121, 122, 123, 124, 125, 126, 127, 128, 129, 130, 131, 132, 133, 134, 135,
        136, 137, 138, 139, 140, 141, 142, 143, 144, 145, 146, 147, 148, 149, 150, 151, 152, 153,
        154, 155, 156, 157, 158, 159, 160, 170, 288, 289, 317, 327, 354, 484, 485, 486, 500, 503,
        532, 544, 632, 633, 634, 635, 636, 642, 644, 645, 646, 647, 648, 649, 650, 652, 662, 663,
    ];
    for &ex in RAW_HTML {
        assert!(map.insert(ex, PolicyDeviation::RawHtmlEscaped).is_none());
    }

    // GFM §4.10 Tables (extension) HTML formatting conventions.
    const TABLE_HTML: &[u16] = &[198, 199, 200, 201, 202, 204, 205];
    for &ex in TABLE_HTML {
        assert!(map
            .insert(ex, PolicyDeviation::TableHtmlConventions)
            .is_none());
    }

    // GFM §5.3 Task list items (extension) accessible <label class="task-item"> wrapping.
    const TASK_CHECKBOXES: &[u16] = &[279, 280];
    for &ex in TASK_CHECKBOXES {
        assert!(map
            .insert(ex, PolicyDeviation::AccessibleTaskCheckboxes)
            .is_none());
    }

    // CommonMark §6.7 Autolinks examples where GFM 0.29 spec disables `autolink`
    // extension, while `strict_gfm()` enables GFM §6.9 extended autolinks.
    const EXT_AUTOLINK_IN_CM: &[u16] = &[614, 616, 619, 620];
    for &ex in EXT_AUTOLINK_IN_CM {
        assert!(map
            .insert(ex, PolicyDeviation::ExtendedAutolinkInCommonMarkSection)
            .is_none());
    }

    // Leading `---\nFoo\n---\n` parsed as YAML frontmatter in `strict_gfm()`.
    assert!(map.insert(66, PolicyDeviation::GitHubFrontmatter).is_none());

    // CommonMark 0.30/0.31 emphasis rule updates in `pulldown-cmark` 0.13.6.
    const CM031_EVOLUTION: &[u16] = &[398, 426, 434, 435, 436, 473, 474, 475, 477];
    for &ex in CM031_EVOLUTION {
        assert!(map
            .insert(ex, PolicyDeviation::CommonMark031Evolution)
            .is_none());
    }

    map
}

fn load_spec() -> Vec<SpecExample> {
    let examples: Vec<SpecExample> =
        serde_json::from_str(SPEC_JSON).expect("vendored GFM 0.29 spec.json must parse");
    assert_eq!(
        examples.len(),
        672,
        "GFM 0.29 spec must contain exactly 672 examples"
    );
    examples
}

fn strict_gfm_options() -> ExportOptions<'static> {
    ExportOptions {
        file_access: FileAccess::None,
        dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::strict_gfm()),
        ..Default::default()
    }
}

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
        // The anchor's label names its heading ("Link to section: Foo"), so
        // match any `aria-label` rather than one fixed string.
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
/// GFM `<pre>` (including the list-item newline emitted before native
/// `Tag::CodeBlock` events). The emitter and the shared `a11y`
/// post-processor both mark `<pre>` keyboard-scrollable; this undoes either.
fn strip_focusable_pre(html: &str) -> String {
    html.replace("<li><pre tabindex=\"0\">", "<li>\n<pre>")
        .replace("<pre tabindex=\"0\">", "<pre>")
}

fn decode_attr_entities(val: &str) -> String {
    val.replace("&amp;", "&")
        .replace("&quot;", "\"")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}

fn normalize_expected_url_policy(exp_html: &str) -> String {
    // The spec renders with `FileAccess::None`, so expected links follow the
    // same export policy: `file:` is refused there like any disallowed URL.
    let link_policy =
        markdev::html::ExportSecurityPolicy::from_export_options(&strict_gfm_options(), false);
    let mut out = String::with_capacity(exp_html.len());
    let mut rest = exp_html;
    while let Some(pos) = rest.find("<a href=\"") {
        let after = &rest[pos + 9..];
        let Some(end_quote) = after.find('"') else {
            out.push_str(&rest[..pos + 9]);
            out.push_str(after);
            return out;
        };
        let raw_href = &after[..end_quote];
        let decoded = decode_attr_entities(raw_href);

        // Bare `ftp://` autolinks in GFM §6.9 are intentionally left as plain
        // text by `scan_gfm_autolinks` rather than emitting dead `<a href="#">`.
        if decoded.starts_with("ftp://") {
            let link_tail = &after[end_quote + 1..];
            if let Some(after_gt) = link_tail.strip_prefix('>') {
                if let Some(close_a) = after_gt.find("</a>") {
                    out.push_str(&rest[..pos]);
                    out.push_str(&after_gt[..close_a]);
                    rest = &after_gt[close_a + 4..];
                    continue;
                }
            }
        }

        out.push_str(&rest[..pos + 9]);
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

fn normalize_expected_raw_html(markdown: &str, exp_html: &str) -> String {
    use pulldown_cmark::{Event, Parser};

    // GFM §6.11 tagfilter escapes only `<` on a subset of tags (e.g. `&lt;title>`).
    // Normalize GFM §6.11 partial-escaped `<` back to raw `<` before applying
    // MarkDev's full closed-CSP escaping across all raw HTML tokens.
    let mut exp_unfiltered = exp_html.to_owned();
    for tag in [
        "title",
        "textarea",
        "style",
        "xmp",
        "iframe",
        "noembed",
        "noframes",
        "script",
        "plaintext",
    ] {
        for variant in [tag.to_owned(), tag.to_ascii_uppercase()] {
            exp_unfiltered =
                exp_unfiltered.replace(&format!("&lt;{variant}"), &format!("<{variant}"));
            exp_unfiltered =
                exp_unfiltered.replace(&format!("&lt;/{variant}"), &format!("</{variant}"));
        }
    }

    let mut tokens: Vec<String> = Vec::new();
    for event in Parser::new_ext(markdown, options_for(SyntaxExtensions::strict_gfm())) {
        if let Event::Html(raw) | Event::InlineHtml(raw) = event {
            tokens.push(raw.into_string());
        }
    }

    let mut out = String::with_capacity(exp_unfiltered.len() + 64);
    let mut cursor = 0usize;
    for token in &tokens {
        if token.is_empty() {
            continue;
        }
        let Some(rel) = exp_unfiltered[cursor..].find(token.as_str()) else {
            break;
        };
        out.push_str(&exp_unfiltered[cursor..cursor + rel]);
        if out.ends_with("<li>\n") && token.starts_with('<') && token.ends_with('\n') {
            out.pop();
        }
        out.push_str(&escape_raw_html_text(token));
        cursor += rel + token.len();
    }
    out.push_str(&exp_unfiltered[cursor..]);
    out
}

/// Normalizes `pulldown-cmark` table HTML conventions (`style="text-align: ..."`,
/// inter-tag newlines, and empty `<tbody></tbody>`) to GFM 0.29 canonical form
/// so table structure, cell contents, and column alignments are compared exactly.
fn normalize_table_html(html: &str) -> String {
    // MarkDev wraps each table in a keyboard-scrollable `.table-wrap` and
    // scopes header cells to their column; GFM's reference HTML has neither.
    let s = html
        .replace(
            "<div class=\"table-wrap\" tabindex=\"0\">\n<table>",
            "<table>",
        )
        .replace("</table>\n</div>", "</table>")
        .replace("<th scope=\"col\"", "<th")
        .replace(" style=\"text-align: left\"", " align=\"left\"")
        .replace(" style=\"text-align: center\"", " align=\"center\"")
        .replace(" style=\"text-align: right\"", " align=\"right\"")
        .replace("<tbody>\n</tbody>", "")
        .replace("<tbody></tbody>", "");
    // Normalize inter-tag newlines inside table markup while preserving text.
    let mut out = String::with_capacity(s.len());
    let mut in_table = false;
    let mut rest = s.as_str();
    while !rest.is_empty() {
        if rest.starts_with("<table>") {
            in_table = true;
            out.push_str("<table>");
            rest = &rest[7..];
            if let Some(after_nl) = rest.strip_prefix('\n') {
                rest = after_nl;
            }
            continue;
        }
        if rest.starts_with("</table>") {
            in_table = false;
            out.push_str("</table>");
            rest = &rest[8..];
            continue;
        }
        if in_table && rest.starts_with(">\n<") {
            out.push('>');
            rest = &rest[2..];
            continue;
        }
        let ch = rest.chars().next().unwrap();
        out.push(ch);
        rest = &rest[ch.len_utf8()..];
    }
    out
}

/// Normalizes MarkDev's accessible `<label class="task-item">` task checkbox
/// markup back to GFM 0.29's `<input ... disabled="" type="checkbox"> ` form
/// so list structure, checked state, and task text are compared exactly.
fn normalize_task_checkbox_html(html: &str) -> String {
    html.replace(
        "<label class=\"task-item\"><input disabled=\"\" type=\"checkbox\"/>\n",
        "<input disabled=\"\" type=\"checkbox\"> ",
    )
    .replace(
        "<label class=\"task-item\"><input disabled=\"\" type=\"checkbox\" checked=\"\"/>\n",
        "<input checked=\"\" disabled=\"\" type=\"checkbox\"> ",
    )
    .replace("</label>", "")
}

fn maybe_write_spec_summary(
    total: usize,
    direct_pass: usize,
    policy_deviation: usize,
    xfail: usize,
) {
    let Ok(dir) = std::env::var("MARKDEV_SPEC_RESULTS_DIR") else {
        return;
    };
    let dir_path = PathBuf::from(dir);
    let _ = fs::create_dir_all(&dir_path);
    let summary = format!(
        "{{\n  \"spec\": \"gfm-0.29\",\n  \"total\": {total},\n  \"pass\": {direct_pass},\n  \"policy_deviation\": {policy_deviation},\n  \"xfail\": {xfail}\n}}\n"
    );
    fs::write(dir_path.join("gfm-0.29.json"), summary)
        .expect("writing GFM 0.29 spec summary JSON must succeed");
}

#[test]
fn gfm_0_29_corpus_all_672_examples() {
    let examples = load_spec();
    let manifest = policy_manifest();
    let opts = strict_gfm_options();

    let mut unexpected_diffs = Vec::new();
    let mut stale_deviations = Vec::new();
    let mut direct_pass = 0usize;
    let mut policy_dev_count = 0usize;

    for ex in &examples {
        // 1. Validate `markdev-md` parses every example cleanly with valid UTF-16 ranges.
        let parsed = parse_checked_with_extensions(&ex.markdown, SyntaxExtensions::strict_gfm())
            .unwrap_or_else(|err| {
                panic!(
                    "markdev-md failed on GFM 0.29 example {} [{}]: {err:?}\nMD: {:?}",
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

        // 2. Validate `markdev-html` against GFM 0.29 expected HTML.
        let got = render_fragment(&ex.markdown, &opts)
            .unwrap_or_else(|err| {
                panic!(
                    "markdev-html failed on GFM 0.29 example {} [{}]: {err:?}",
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
                        "ex {} [{}] (ext={:?}):\n  MD : {:?}\n  EXP: {:?}\n  GOT: {:?}",
                        ex.example, ex.section, ex.extensions, ex.markdown, ex.html, got
                    ));
                } else {
                    direct_pass += 1;
                }
            }
            Some(policy) => {
                if norm_got == norm_exp {
                    stale_deviations.push(format!(
                        "ex {} [{}] listed as {policy:?} now matches GFM 0.29 directly",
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
                                "ex {} [{}] (HeadingAnchorLinks) diverges after stripping anchors:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, norm_exp, stripped
                            ));
                        }
                    }
                    PolicyDeviation::LazyImageLoading => {
                        let stripped = strip_lazy_image_loading(&norm_got);
                        if stripped != norm_exp {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (LazyImageLoading) diverges after stripping loading=\"lazy\":\n  EXP: {:?}\n  GOT: {:?}",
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
                    PolicyDeviation::TableHtmlConventions => {
                        let norm_got_tbl = normalize_table_html(&norm_got);
                        let norm_exp_tbl = normalize_table_html(&norm_exp);
                        if norm_got_tbl != norm_exp_tbl {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (TableHtmlConventions) diverges after normalizing table conventions:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, norm_exp_tbl, norm_got_tbl
                            ));
                        }
                    }
                    PolicyDeviation::AccessibleTaskCheckboxes => {
                        let norm_got_task = normalize_task_checkbox_html(&norm_got);
                        if norm_got_task != norm_exp {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (AccessibleTaskCheckboxes) diverges after normalizing task labels:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, norm_exp, norm_got_task
                            ));
                        }
                    }
                    PolicyDeviation::ExtendedAutolinkInCommonMarkSection => {
                        let without_autolink = render_fragment(
                            &ex.markdown,
                            &ExportOptions {
                                file_access: FileAccess::None,
                                dialect_policy: DialectPolicy::Explicit(
                                    SyntaxExtensions::strict_gfm()
                                        - SyntaxExtensions::GFM_AUTOLINKS,
                                ),
                                ..Default::default()
                            },
                        )
                        .unwrap()
                        .html;
                        if normalize_text_quotes(&without_autolink) != norm_exp {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (ExtendedAutolinkInCommonMarkSection) diverges even without GFM_AUTOLINKS:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, norm_exp, without_autolink
                            ));
                        }
                        if !got.contains("<a href=\"") {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (ExtendedAutolinkInCommonMarkSection) did not emit bare autolink:\n  GOT: {:?}",
                                ex.example, ex.section, got
                            ));
                        }
                    }
                    PolicyDeviation::GitHubFrontmatter => {
                        let without_fm = render_fragment(
                            &ex.markdown,
                            &ExportOptions {
                                file_access: FileAccess::None,
                                dialect_policy: DialectPolicy::Explicit(
                                    SyntaxExtensions::strict_gfm() - SyntaxExtensions::FRONTMATTER,
                                ),
                                ..Default::default()
                            },
                        )
                        .unwrap()
                        .html;
                        let stripped_without_fm =
                            strip_heading_anchors(&normalize_text_quotes(&without_fm));
                        if stripped_without_fm != norm_exp {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (GitHubFrontmatter) diverges without FRONTMATTER:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, norm_exp, stripped_without_fm
                            ));
                        }
                        let stripped = strip_heading_anchors(&norm_got);
                        if stripped != "<h2>Bar</h2>\n<p>Baz</p>\n" {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (GitHubFrontmatter) unexpected frontmatter output:\n  GOT: {:?}",
                                ex.example, ex.section, stripped
                            ));
                        }
                    }
                    PolicyDeviation::CommonMark031Evolution => {
                        let mut cm031_html = String::new();
                        pulldown_cmark::html::push_html(
                            &mut cm031_html,
                            pulldown_cmark::Parser::new_ext(
                                &ex.markdown,
                                options_for(SyntaxExtensions::strict_gfm()),
                            ),
                        );
                        if norm_got != normalize_text_quotes(&cm031_html) {
                            unexpected_diffs.push(format!(
                                "ex {} [{}] (CommonMark031Evolution) diverges from CommonMark 0.31.2:\n  EXP: {:?}\n  GOT: {:?}",
                                ex.example, ex.section, cm031_html, norm_got
                            ));
                        }
                    }
                }
            }
        }
    }

    assert!(
        stale_deviations.is_empty(),
        "Stale GFM 0.29 policy manifest entries ({}):\n{}",
        stale_deviations.len(),
        stale_deviations.join("\n")
    );
    assert!(
        unexpected_diffs.is_empty(),
        "Unexpected GFM 0.29 divergences ({}):\n{}",
        unexpected_diffs.len(),
        unexpected_diffs.join("\n")
    );
    assert_eq!(direct_pass + policy_dev_count, examples.len());

    maybe_write_spec_summary(examples.len(), direct_pass, policy_dev_count, 0);
}

#[test]
fn bare_autolinks_match_across_markdev_md_and_markdev_html_and_stay_off_in_commonmark() {
    let source = "\
Visit www.example.com and https://example.org/docs?q=Markup+(business) or email team@example.com.

Code `www.notalink.com` and [label www.inlink.com](https://target.example) and ![alt www.inimg.com](img.png).

```
https://in-code-fence.example.com
```
";

    for ext in [
        SyntaxExtensions::strict_gfm(),
        SyntaxExtensions::obsidian_vault(),
    ] {
        let parsed = parse_checked_with_extensions(source, ext).unwrap();
        let units: Vec<u16> = source.encode_utf16().collect();
        let links: Vec<(String, Option<&str>)> = parsed
            .spans
            .iter()
            .filter(|s| s.kind == SpanKind::Link as u16)
            .map(|s| {
                let text = String::from_utf16_lossy(&units[s.start as usize..s.end as usize]);
                let url = parsed.strings.get(s.data as usize).map(String::as_str);
                (text, url)
            })
            .collect();

        assert_eq!(
            links,
            vec![
                ("www.example.com".to_owned(), Some("http://www.example.com")),
                (
                    "https://example.org/docs?q=Markup+(business)".to_owned(),
                    Some("https://example.org/docs?q=Markup+(business)"),
                ),
                (
                    "team@example.com".to_owned(),
                    Some("mailto:team@example.com")
                ),
                (
                    "label www.inlink.com".to_owned(),
                    Some("https://target.example"),
                ),
            ],
            "markdev-md link spans mismatch for {ext:?}"
        );

        let html = render_fragment(
            source,
            &ExportOptions {
                file_access: FileAccess::None,
                dialect_policy: DialectPolicy::Explicit(ext),
                ..Default::default()
            },
        )
        .unwrap()
        .html;

        assert!(
            html.contains("<a href=\"http://www.example.com\">www.example.com</a>"),
            "{html}"
        );
        assert!(
            html.contains("<a href=\"https://example.org/docs?q=Markup+(business)\">https://example.org/docs?q=Markup+(business)</a>"),
            "{html}"
        );
        assert!(
            html.contains("<a href=\"mailto:team@example.com\">team@example.com</a>"),
            "{html}"
        );
        assert!(html.contains("<code>www.notalink.com</code>"), "{html}");
        assert!(
            html.contains("<a href=\"https://target.example\">label www.inlink.com</a>"),
            "{html}"
        );
        assert!(
            !html.contains("href=\"http://www.inlink.com\"")
                && !html.contains("href=\"http://www.inimg.com\"")
                && !html.contains("href=\"https://in-code-fence.example.com\""),
            "code, existing links, and image alt text must never be autolinked: {html}"
        );
    }

    // Pure CommonMark mode must not link bare URLs or emails in either engine.
    let cm_parsed = parse_checked_with_extensions(source, SyntaxExtensions::commonmark()).unwrap();
    let cm_links: Vec<_> = cm_parsed
        .spans
        .iter()
        .filter(|s| s.kind == SpanKind::Link as u16)
        .collect();
    assert_eq!(
        cm_links.len(),
        1,
        "only the explicit Markdown link should be a Link span in commonmark()"
    );
    let cm_html = render_fragment(
        source,
        &ExportOptions {
            file_access: FileAccess::None,
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::commonmark()),
            ..Default::default()
        },
    )
    .unwrap()
    .html;
    assert!(!cm_html.contains("href=\"http://www.example.com\""));
    assert!(!cm_html.contains("href=\"https://example.org/docs"));
    assert!(!cm_html.contains("href=\"mailto:team@example.com\""));
}

#[test]
fn gfm_section_6_11_disallowed_raw_html_tags_are_all_escaped() {
    let tags = [
        "title",
        "textarea",
        "style",
        "xmp",
        "iframe",
        "noembed",
        "noframes",
        "script",
        "plaintext",
    ];
    let opts = strict_gfm_options();
    for tag in tags {
        for sample in [
            format!("<{tag}>payload</{tag}>\n"),
            format!("Inline <{tag}>payload</{tag}> text.\n"),
            format!(
                "<{}>UPPER</{}>\n",
                tag.to_ascii_uppercase(),
                tag.to_ascii_uppercase()
            ),
        ] {
            let html = render_fragment(&sample, &opts).unwrap().html;
            assert!(
                !html.contains(&format!("<{tag}"))
                    && !html.contains(&format!("<{}", tag.to_ascii_uppercase())),
                "disallowed GFM §6.11 tag <{tag}> must be escaped: {html}"
            );
            assert!(html.contains("&lt;"), "expected escaped tag in: {html}");
        }
    }
}
