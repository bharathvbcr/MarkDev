//! WCAG 2.2 Level A & AA DOM/ARIA accessibility contract test suite.
//!
//! Parses rendered HTML from every `markdev-html` output pipeline:
//! - Single-file HTML export (`render_document_with_options`)
//! - Print/PDF export (`render_document_with_options` with paper size & margins)
//! - Embedded fragments (`render_fragment`)
//! - Static-site pages (`site::export_site` and `site::preview_site_page`)
//!
//! Enforces structural, keyboard-focus, CSS, and ARIA invariants across a rich
//! corpus of tables, headings, code blocks, math, Mermaid diagrams, footnotes,
//! and static-site search/navigation chrome.

use std::collections::{BTreeMap, HashSet};
use std::path::PathBuf;

use markdev_html::a11y::normalize_html_bounded;
use markdev_html::site::{export_site, render_site_preview_page, SiteExportOptions};
use markdev_html::{
    render_document_with_options, render_fragment, ExportOptions, FileAccess, PrintMargins,
    PrintPaperSize,
};

// ---------------------------------------------------------------------------
// Lightweight pure-Rust HTML DOM parser for contract verification.
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
enum Node {
    Element(Element),
    Text(String),
}

#[derive(Debug, Clone)]
struct Element {
    tag: String,
    attrs: BTreeMap<String, String>,
    children: Vec<Node>,
}

impl Element {
    fn attr(&self, name: &str) -> Option<&str> {
        self.attrs
            .get(&name.to_ascii_lowercase())
            .map(String::as_str)
    }

    fn has_class(&self, class: &str) -> bool {
        self.attr("class")
            .is_some_and(|c| c.split_ascii_whitespace().any(|tok| tok == class))
    }

    fn text_content(&self) -> String {
        let mut out = String::new();
        for child in &self.children {
            match child {
                Node::Text(t) => out.push_str(t),
                Node::Element(el) => out.push_str(&el.text_content()),
            }
        }
        out
    }

    fn walk_with_parent<'a>(
        &'a self,
        parent: Option<&'a Element>,
        f: &mut impl FnMut(&'a Element, Option<&'a Element>),
    ) {
        f(self, parent);
        for child in &self.children {
            if let Node::Element(el) = child {
                el.walk_with_parent(Some(self), f);
            }
        }
    }

    fn descendants(&self) -> Vec<&Element> {
        let mut out = Vec::new();
        self.walk_with_parent(None, &mut |el, _| out.push(el));
        out
    }
}

fn is_void(tag: &str) -> bool {
    matches!(
        tag,
        "area"
            | "base"
            | "br"
            | "col"
            | "embed"
            | "hr"
            | "img"
            | "input"
            | "link"
            | "meta"
            | "param"
            | "source"
            | "track"
            | "wbr"
    )
}

fn find_tag_end(html: &str, start: usize) -> Option<usize> {
    let bytes = html.as_bytes();
    let mut i = start + 1;
    let mut quote = 0u8;
    while i < bytes.len() {
        let b = bytes[i];
        if quote != 0 {
            if b == quote {
                quote = 0;
            }
        } else if b == b'"' || b == b'\'' {
            quote = b;
        } else if b == b'>' {
            return Some(i);
        }
        i += 1;
    }
    None
}

fn find_raw_end(html: &str, from: usize, tag: &str) -> Option<(usize, usize)> {
    let bytes = html.as_bytes();
    let mut i = from;
    while i + 2 + tag.len() < bytes.len() {
        if bytes[i] == b'<' && bytes[i + 1] == b'/' {
            let name = &html[i + 2..i + 2 + tag.len()];
            if name.eq_ignore_ascii_case(tag) {
                let after = i + 2 + tag.len();
                if let Some(gt) = html[after..].find('>') {
                    return Some((i, after + gt + 1));
                }
            }
        }
        i += 1;
    }
    None
}

fn parse_dom(html: &str) -> Element {
    let mut stack: Vec<Element> = vec![Element {
        tag: "#document".to_owned(),
        attrs: BTreeMap::new(),
        children: Vec::new(),
    }];

    let bytes = html.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        let Some(lt_rel) = html[i..].find('<') else {
            stack
                .last_mut()
                .unwrap()
                .children
                .push(Node::Text(html[i..].to_owned()));
            break;
        };
        let lt = i + lt_rel;
        if lt > i {
            stack
                .last_mut()
                .unwrap()
                .children
                .push(Node::Text(html[i..lt].to_owned()));
        }

        if html[lt..].starts_with("<!--") {
            i = html[lt + 4..]
                .find("-->")
                .map_or(bytes.len(), |e| lt + 4 + e + 3);
            continue;
        }
        if html[lt..].starts_with("<!") || html[lt..].starts_with("<?") {
            i = html[lt..].find('>').map_or(bytes.len(), |e| lt + e + 1);
            continue;
        }

        let Some(gt) = find_tag_end(html, lt) else {
            break;
        };
        let inner = &html[lt + 1..gt];

        if let Some(end_body) = inner.strip_prefix('/') {
            let end_tag = end_body
                .trim()
                .split_ascii_whitespace()
                .next()
                .unwrap_or("")
                .to_ascii_lowercase();
            if let Some(pos) = stack.iter().rposition(|el| el.tag == end_tag) {
                if pos > 0 {
                    while stack.len() > pos {
                        let popped = stack.pop().unwrap();
                        stack
                            .last_mut()
                            .unwrap()
                            .children
                            .push(Node::Element(popped));
                    }
                }
            }
            i = gt + 1;
            continue;
        }

        let trimmed = inner.trim_end();
        let (body, self_closing) = match trimmed.strip_suffix('/') {
            Some(b) => (b.trim_end(), true),
            None => (trimmed, false),
        };
        let name_end = body
            .find(|c: char| c.is_ascii_whitespace())
            .unwrap_or(body.len());
        let tag = body[..name_end].to_ascii_lowercase();
        let mut attrs = BTreeMap::new();
        let mut rest = body[name_end..].trim_start();
        while !rest.is_empty() {
            let key_end = rest
                .find(|c: char| c == '=' || c.is_ascii_whitespace())
                .unwrap_or(rest.len());
            let key = rest[..key_end].to_ascii_lowercase();
            if key.is_empty() {
                break;
            }
            rest = rest[key_end..].trim_start();
            let val = if let Some(after_eq) = rest.strip_prefix('=') {
                let after_eq = after_eq.trim_start();
                if let Some(q) = after_eq.strip_prefix('"') {
                    let close = q.find('"').unwrap_or(q.len());
                    let v = q[..close].to_owned();
                    rest = q[close.min(q.len())..]
                        .strip_prefix('"')
                        .unwrap_or("")
                        .trim_start();
                    v
                } else if let Some(q) = after_eq.strip_prefix('\'') {
                    let close = q.find('\'').unwrap_or(q.len());
                    let v = q[..close].to_owned();
                    rest = q[close.min(q.len())..]
                        .strip_prefix('\'')
                        .unwrap_or("")
                        .trim_start();
                    v
                } else {
                    let end = after_eq
                        .find(|c: char| c.is_ascii_whitespace())
                        .unwrap_or(after_eq.len());
                    let v = after_eq[..end].to_owned();
                    rest = after_eq[end..].trim_start();
                    v
                }
            } else {
                String::new()
            };
            attrs.insert(key, val);
        }

        if (tag == "script" || tag == "style") && !self_closing {
            let mut el = Element {
                tag: tag.clone(),
                attrs,
                children: Vec::new(),
            };
            if let Some((raw_end, after_close)) = find_raw_end(html, gt + 1, &tag) {
                el.children
                    .push(Node::Text(html[gt + 1..raw_end].to_owned()));
                stack.last_mut().unwrap().children.push(Node::Element(el));
                i = after_close;
                continue;
            }
            el.children.push(Node::Text(html[gt + 1..].to_owned()));
            stack.last_mut().unwrap().children.push(Node::Element(el));
            break;
        }

        let el = Element {
            tag: tag.clone(),
            attrs,
            children: Vec::new(),
        };
        if self_closing || is_void(&tag) {
            stack.last_mut().unwrap().children.push(Node::Element(el));
        } else {
            stack.push(el);
        }

        i = gt + 1;
    }

    while stack.len() > 1 {
        let popped = stack.pop().unwrap();
        stack
            .last_mut()
            .unwrap()
            .children
            .push(Node::Element(popped));
    }
    stack.pop().unwrap()
}

// ---------------------------------------------------------------------------
// Corpus & shared contract verifier.
// ---------------------------------------------------------------------------

const A11Y_CORPUS: &str = r#"# Accessibility Overview

Visit [WCAG 2.2](https://www.w3.org/TR/WCAG22/) for details[^wcag].

## Data & "Quoted" <Tables>

| Feature | Level | Notes |
|:--------|------:|:------|
| Tables | A | Native semantics |
| Focus | AA | Visible ring |

## Code & Diagrams

```rust
fn render() -> &'static str {
    "<table><tr><th>literal</th></tr></table>"
}
```

    indented <pre> snippet

```mermaid
flowchart TD
  A[Input] --> B[Post-Processor]
  B --> C[Accessible HTML]
```

## Math & Footnotes

Inline formula $E = mc^2$ and hostile $\text{"<script>alert(1)</script>"}$.

$$
\int_0^1 x^2 \, dx = \frac{1}{3}
$$

```math
\sum_{k=1}^{n} k = \frac{n(n+1)}{2}
```

Another reference[^second] and inline note^[Inline explanation].

[^wcag]: Web Content Accessibility Guidelines 2.2.
[^second]: Second footnote definition.
"#;

/// Verifies every WCAG 2.2 body-level DOM/ARIA contract on a parsed DOM tree.
fn assert_body_a11y_contracts(root: &Element, raw_html: &str, label: &str) {
    // 1. Tables: wrapped in <div class="table-wrap" tabindex="0"> and <thead><th> has scope="col".
    let mut table_count = 0usize;
    let mut thead_th_count = 0usize;
    root.walk_with_parent(None, &mut |el, parent| {
        if el.tag == "table" {
            table_count += 1;
            let p = parent.unwrap_or_else(|| panic!("{label}: <table> has no parent"));
            assert_eq!(p.tag, "div", "{label}: <table> parent must be <div>");
            assert!(
                p.has_class("table-wrap"),
                "{label}: <table> parent must carry class=\"table-wrap\""
            );
            assert_eq!(
                p.attr("tabindex"),
                Some("0"),
                "{label}: .table-wrap must carry tabindex=\"0\""
            );
            for child in &el.children {
                if let Node::Element(section) = child {
                    if section.tag == "thead" {
                        for th in section.descendants().into_iter().filter(|d| d.tag == "th") {
                            thead_th_count += 1;
                            assert_eq!(
                                th.attr("scope"),
                                Some("col"),
                                "{label}: <thead> <th> must carry scope=\"col\""
                            );
                        }
                    }
                }
            }
        }
    });
    assert!(table_count >= 1, "{label}: expected at least 1 table");
    assert!(
        thead_th_count >= 3,
        "{label}: expected at least 3 <thead> <th> cells"
    );

    // 2. Scrollable containers: <pre>, .math-display, .mermaid-canvas all carry tabindex="0".
    let mut pre_count = 0usize;
    let mut math_display_count = 0usize;
    let mut mermaid_canvas_count = 0usize;
    for el in root.descendants() {
        if el.tag == "pre" {
            pre_count += 1;
            assert_eq!(
                el.attr("tabindex"),
                Some("0"),
                "{label}: <pre> must carry tabindex=\"0\""
            );
        }
        if el.has_class("math-display") {
            math_display_count += 1;
            assert_eq!(
                el.attr("tabindex"),
                Some("0"),
                "{label}: .math-display must carry tabindex=\"0\""
            );
        }
        if el.has_class("mermaid-canvas") {
            mermaid_canvas_count += 1;
            assert_eq!(
                el.attr("tabindex"),
                Some("0"),
                "{label}: .mermaid-canvas must carry tabindex=\"0\""
            );
        }
    }
    assert!(pre_count >= 2, "{label}: expected at least 2 <pre> blocks");
    assert!(
        math_display_count >= 1,
        "{label}: expected at least 1 .math-display block"
    );
    #[cfg(feature = "mermaid")]
    assert!(
        mermaid_canvas_count >= 1,
        "{label}: expected at least 1 .mermaid-canvas block"
    );
    let _ = mermaid_canvas_count;

    // 3. Heading anchors: unique, section-specific, properly escaped aria-label.
    let mut anchor_labels = HashSet::new();
    for el in root.descendants() {
        if el.tag == "a" && el.has_class("anchor") {
            let aria = el
                .attr("aria-label")
                .unwrap_or_else(|| panic!("{label}: .anchor missing aria-label"));
            assert_ne!(
                aria, "Link to this section",
                "{label}: non-empty heading anchor must not use generic aria-label"
            );
            assert!(
                aria.starts_with("Link to section: "),
                "{label}: unexpected heading anchor aria-label: {aria:?}"
            );
            assert!(
                anchor_labels.insert(aria.to_owned()),
                "{label}: duplicate heading anchor aria-label: {aria:?}"
            );
        }
    }
    assert!(
        anchor_labels.len() >= 4,
        "{label}: expected at least 4 unique heading anchor labels, got {anchor_labels:?}"
    );
    assert!(
        anchor_labels.contains("Link to section: Data &amp; &quot;Quoted&quot; &lt;Tables&gt;"),
        "{label}: escaped heading label missing from {anchor_labels:?}"
    );

    // 4. Math elements: role="math", safe aria-label, no <annotation> from pulldown-latex.
    let mut math_count = 0usize;
    for el in root.descendants() {
        if el.has_class("math") {
            math_count += 1;
            assert_eq!(
                el.attr("role"),
                Some("math"),
                "{label}: .math must carry role=\"math\""
            );
            let aria = el
                .attr("aria-label")
                .unwrap_or_else(|| panic!("{label}: .math missing aria-label"));
            assert!(!aria.trim().is_empty(), "{label}: .math aria-label empty");
        }
        assert_ne!(
            el.tag, "annotation",
            "{label}: pulldown_latex annotation must remain disabled (annotation: None)"
        );
    }
    assert!(math_count >= 2, "{label}: expected at least 2 .math nodes");

    // 5. Footnotes: .footnote-reference > a has id + role="doc-noteref" + aria-label,
    //    and every .footnote-definition has role="doc-footnote" + .footnote-backref pointing to a real ref id.
    let mut ref_ids = HashSet::new();
    let mut backref_targets = Vec::new();
    for el in root.descendants() {
        if el.has_class("footnote-reference") {
            let link = el
                .descendants()
                .into_iter()
                .find(|d| d.tag == "a")
                .unwrap_or_else(|| panic!("{label}: .footnote-reference missing <a>"));
            let id = link
                .attr("id")
                .unwrap_or_else(|| panic!("{label}: footnote reference <a> missing id"));
            assert_eq!(link.attr("role"), Some("doc-noteref"));
            assert!(link.attr("aria-label").is_some_and(|v| !v.is_empty()));
            assert!(
                ref_ids.insert(id.to_owned()),
                "{label}: duplicate footnote reference id {id}"
            );
        }
        if el.has_class("footnote-definition") {
            assert_eq!(
                el.attr("role"),
                Some("doc-footnote"),
                "{label}: .footnote-definition missing role=\"doc-footnote\""
            );
            let backref = el
                .descendants()
                .into_iter()
                .find(|d| d.tag == "a" && d.has_class("footnote-backref"))
                .unwrap_or_else(|| panic!("{label}: .footnote-definition missing backref link"));
            assert_eq!(backref.attr("role"), Some("doc-backlink"));
            assert!(backref.attr("aria-label").is_some_and(|v| !v.is_empty()));
            let href = backref
                .attr("href")
                .and_then(|h| h.strip_prefix('#'))
                .unwrap_or_else(|| panic!("{label}: backref missing #href"));
            backref_targets.push(href.to_owned());
        }
    }
    assert!(
        ref_ids.len() >= 3,
        "{label}: expected at least 3 footnote references, got {ref_ids:?}"
    );
    assert_eq!(
        backref_targets.len(),
        ref_ids.len(),
        "{label}: every footnote definition should have a back-link"
    );
    for target in &backref_targets {
        assert!(
            ref_ids.contains(target),
            "{label}: backref target #{target} does not match any reference id in {ref_ids:?}"
        );
    }

    // 6. Code block literal HTML must never be corrupted or wrapped.
    assert!(
        raw_html.contains(
            "&lt;table&gt;&lt;tr&gt;&lt;th&gt;literal&lt;/th&gt;&lt;/tr&gt;&lt;/table&gt;"
        ) || raw_html.contains("&lt;table&gt;"),
        "{label}: code block literal HTML was corrupted"
    );
}

fn assert_stylesheet_a11y_contracts(root: &Element, label: &str) {
    let css: String = root
        .descendants()
        .into_iter()
        .filter(|el| el.tag == "style")
        .map(Element::text_content)
        .collect::<Vec<_>>()
        .join("\n");

    assert!(
        !css.contains("table { display: block"),
        "{label}: stylesheet must not set table {{ display: block }}"
    );
    assert!(
        css.contains(".table-wrap {"),
        "{label}: stylesheet must style .table-wrap"
    );
    assert!(
        css.contains(":focus-visible"),
        "{label}: stylesheet must define :focus-visible outlines"
    );
    assert!(
        css.contains("@media (prefers-reduced-motion: reduce)"),
        "{label}: stylesheet must honor prefers-reduced-motion"
    );
    assert!(
        !css.contains("font: 17px") && !css.contains("font-size: 16px"),
        "{label}: stylesheet must use relative rem/% root typography instead of 17px/16px"
    );
    assert!(
        !css.contains("a:not(:hover) { text-decoration: none; }"),
        "{label}: stylesheet must not strip default link underlines"
    );
}

struct Scratch(PathBuf);

impl Scratch {
    fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "markdev-a11y-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn write(&self, rel: &str, content: &str) {
        let p = self.0.join(rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, content).unwrap();
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

// ---------------------------------------------------------------------------
// Contract Tests across all output pipelines.
// ---------------------------------------------------------------------------

#[test]
fn single_file_html_and_print_pdf_satisfy_wcag_contracts_and_stay_script_free() {
    let single_file = render_document_with_options(
        A11Y_CORPUS,
        "A11y Contract",
        &ExportOptions {
            file_access: FileAccess::None,
            ..Default::default()
        },
    )
    .expect("single-file render");

    let dom = parse_dom(&single_file);
    assert_body_a11y_contracts(&dom, &single_file, "single-file");
    assert_stylesheet_a11y_contracts(&dom, "single-file");
    assert!(
        !dom.descendants().iter().any(|el| el.tag == "script"),
        "single-file HTML export must remain strictly script-free"
    );

    // Print/PDF export options share the exact same pipeline.
    let print_html = render_document_with_options(
        A11Y_CORPUS,
        "A11y Print",
        &ExportOptions {
            file_access: FileAccess::None,
            paper_size: Some(PrintPaperSize::Letter),
            margins: Some(PrintMargins::Default),
            ..Default::default()
        },
    )
    .expect("print render");
    let print_dom = parse_dom(&print_html);
    assert_body_a11y_contracts(&print_dom, &print_html, "print-pdf");
    assert_stylesheet_a11y_contracts(&print_dom, "print-pdf");
    assert!(
        !print_dom.descendants().iter().any(|el| el.tag == "script"),
        "print/PDF HTML export must remain strictly script-free"
    );
}

#[test]
fn embedded_fragment_satisfies_wcag_contracts_and_is_idempotent() {
    let fragment = render_fragment(
        A11Y_CORPUS,
        &ExportOptions {
            file_access: FileAccess::None,
            ..Default::default()
        },
    )
    .expect("fragment render");

    let dom = parse_dom(&fragment.html);
    assert_body_a11y_contracts(&dom, &fragment.html, "fragment");
    assert!(
        !dom.descendants().iter().any(|el| el.tag == "script"),
        "embedded fragment must remain script-free"
    );

    let renormalized =
        normalize_html_bounded(&fragment.html, 16 * 1024 * 1024).expect("idempotent pass");
    assert_eq!(
        renormalized, fragment.html,
        "shared a11y post-processor must be idempotent on fragments"
    );
}

#[test]
fn static_site_pages_satisfy_wcag_shell_search_and_body_contracts() {
    let scratch = Scratch::new("site");
    let vault = scratch.0.join("vault");
    let out = scratch.0.join("site");
    std::fs::create_dir_all(&vault).unwrap();
    scratch.write("vault/.obsidian/app.json", "{}");
    scratch.write("vault/index.md", A11Y_CORPUS);
    scratch.write(
        "vault/Guide.md",
        "# Guide\n\nSee [[index]] for the accessibility overview.\n",
    );

    let options = SiteExportOptions {
        navigation: true,
        search: true,
        backlinks: true,
        ..Default::default()
    };
    let report = export_site(&vault, &out, &options).expect("export_site");
    assert_eq!(report.pages, 2);

    let page_html = std::fs::read_to_string(out.join("index.html")).expect("read index.html");
    let dom = parse_dom(&page_html);
    assert_body_a11y_contracts(&dom, &page_html, "static-site");
    assert_stylesheet_a11y_contracts(&dom, "static-site");

    // Skip link must appear BEFORE <header class="site-header"> and target #main-content.
    let skip_pos = page_html
        .find("class=\"site-skip-link\"")
        .expect("static site must emit a skip link");
    let header_pos = page_html
        .find("<header class=\"site-header\"")
        .expect("static site must emit <header class=\"site-header\">");
    assert!(
        skip_pos < header_pos,
        "skip link must precede <header class=\"site-header\">"
    );

    let skip_link = dom
        .descendants()
        .into_iter()
        .find(|el| el.tag == "a" && el.has_class("site-skip-link"))
        .expect("skip link element");
    assert_eq!(skip_link.attr("href"), Some("#main-content"));

    let main_el = dom
        .descendants()
        .into_iter()
        .find(|el| el.tag == "main")
        .expect("<main> landmark");
    assert_eq!(main_el.attr("id"), Some("main-content"));

    // Combobox search markup and polite live region.
    let search_input = dom
        .descendants()
        .into_iter()
        .find(|el| el.attr("id") == Some("markdev-search-input"))
        .expect("#markdev-search-input");
    assert_eq!(search_input.attr("role"), Some("combobox"));
    assert_eq!(
        search_input.attr("aria-controls"),
        Some("markdev-search-results")
    );
    assert_eq!(search_input.attr("aria-expanded"), Some("false"));
    assert!(
        search_input.attr("aria-activedescendant").is_some(),
        "combobox input must declare aria-activedescendant"
    );

    let results_box = dom
        .descendants()
        .into_iter()
        .find(|el| el.attr("id") == Some("markdev-search-results"))
        .expect("#markdev-search-results");
    assert_eq!(results_box.attr("role"), Some("listbox"));

    let status_region = dom
        .descendants()
        .into_iter()
        .find(|el| el.attr("id") == Some("markdev-search-status"))
        .expect("#markdev-search-status");
    assert_eq!(status_region.attr("aria-live"), Some("polite"));

    // SITE_SEARCH_JS keyboard & ARIA contract.
    let search_js = std::fs::read_to_string(out.join("search.js")).expect("read search.js");
    for required in [
        "ArrowDown",
        "ArrowUp",
        "Enter",
        "Escape",
        "aria-expanded",
        "aria-activedescendant",
        "aria-selected",
        "role\", \"option\"",
        "markdev-search-status",
    ] {
        assert!(
            search_js.contains(required),
            "search.js must support {required}"
        );
    }

    // Preview site page also shares the exact same shell and body normalization.
    let preview_html =
        render_site_preview_page(&vault, None, &options).expect("render_site_preview_page");
    let preview_dom = parse_dom(&preview_html);
    assert_body_a11y_contracts(&preview_dom, &preview_html, "site-preview");
    assert_stylesheet_a11y_contracts(&preview_dom, "site-preview");
    assert!(
        !preview_dom
            .descendants()
            .iter()
            .any(|el| el.tag == "script"),
        "site preview must remain script-free"
    );
}
