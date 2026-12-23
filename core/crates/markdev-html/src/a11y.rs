//! Shared WCAG 2.2 HTML accessibility post-processor.
//!
//! Normalizes emitted HTML across single-file exports, Print/PDF views,
//! embedded fragments, and static sites in one streaming, tokenizing pass:
//! - Wraps `<table>` in `<div class="table-wrap" tabindex="0">` and attaches
//!   `scope="col"` to `<thead>` `<th>` cells (WCAG 2.2 SC 1.3.1, 2.1.1).
//! - Adds `tabindex="0"` to scrollable containers (`<pre>`, `.math-display`,
//!   `.mermaid-canvas`, `.table-wrap`) when not already present (SC 2.1.1).
//! - Attaches escaped section-specific `aria-label` attributes to heading
//!   `.anchor` links (SC 2.4.4, 4.1.2).
//! - Adds accessible roles, deterministic reference IDs, and back-links to
//!   `.footnote-reference` and `.footnote-definition` pairs (SC 1.3.1, 2.4.4,
//!   4.1.2).
//! - Attaches `role="math"` and safe escaped LaTeX fallback `aria-label`
//!   attributes to `.math` containers without enabling `pulldown_latex`
//!   annotations or touching inner MathML/SVG/code text (SC 1.3.1, 4.1.2).
//!
//! Every output byte flows through the caller's `std::io::Write` sink (such as
//! `BoundedHTMLWriter`), preserving `MAX_OUTPUT_BYTES` memory bounds.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::io::{self, Write};

use crate::svg::ascii_lowercase;

/// Escapes a string for safe inclusion inside a double-quoted HTML attribute.
pub(crate) fn escape_attr(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for ch in value.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

/// Decodes the common HTML entities emitted by `pulldown-cmark` and
/// `markdev-html` so derived attribute values (such as heading labels or
/// `data-latex`) are never double-escaped.
fn decode_basic_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_owned();
    }
    let mut out = String::with_capacity(input.len());
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'&' {
            let rest = &input[i..];
            if rest.starts_with("&amp;") {
                out.push('&');
                i += 5;
                continue;
            } else if rest.starts_with("&lt;") {
                out.push('<');
                i += 4;
                continue;
            } else if rest.starts_with("&gt;") {
                out.push('>');
                i += 4;
                continue;
            } else if rest.starts_with("&quot;") {
                out.push('"');
                i += 6;
                continue;
            } else if rest.starts_with("&#39;") {
                out.push('\'');
                i += 5;
                continue;
            } else if rest.starts_with("&apos;")
                || rest.starts_with("&#x27;")
                || rest.starts_with("&#X27;")
            {
                out.push('\'');
                i += 6;
                continue;
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Collapses runs of ASCII/Unicode whitespace into single spaces and trims ends.
fn normalize_whitespace(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut prev_space = true;
    for ch in input.chars() {
        if ch.is_whitespace() {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

/// A parsed HTML attribute preserving its original name and value.
#[derive(Debug, Clone)]
struct Attr<'a> {
    name: &'a str,
    /// Raw attribute value (without surrounding quotes) when `=` was present.
    value: Option<&'a str>,
}

/// Parsed representation of an HTML start tag `<name attrs...>` or `<name .../>`.
#[derive(Debug)]
struct StartTag<'a> {
    name: &'a str,
    attrs: Vec<Attr<'a>>,
    self_closing: bool,
}

fn is_void_element(name_lower: &str) -> bool {
    matches!(
        name_lower,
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

fn is_heading_tag(name_lower: &str) -> bool {
    matches!(name_lower, "h1" | "h2" | "h3" | "h4" | "h5" | "h6")
}

/// Splits a start tag body (between `<` and `>`) into its name, its attributes
/// as written, and whether it closes itself. `None` when it has no name.
fn split_start_tag(inner: &str) -> Option<(&str, &str, bool)> {
    let trimmed = inner.trim_end();
    let (body, self_closing) = match trimmed.strip_suffix('/') {
        Some(b) => (b.trim_end(), true),
        None => (trimmed, false),
    };
    let name_end = body
        .find(|c: char| c.is_ascii_whitespace())
        .unwrap_or(body.len());
    let name = &body[..name_end];
    if name.is_empty() {
        return None;
    }
    Some((name, skip_space(&body[name_end..]), self_closing))
}

/// `text.trim_start()`, answered from the first byte or two where it can be:
/// attributes are nearly always one space apart.
fn skip_space(text: &str) -> &str {
    match text.as_bytes() {
        [first, ..] if first.is_ascii_graphic() => text,
        [b' ', second, ..] if second.is_ascii_graphic() => &text[1..],
        _ => text.trim_start(),
    }
}

/// Parses a start tag body (between `<` and `>`). The attributes go in `attrs`,
/// whose old contents are dropped, so one buffer can serve every tag.
fn parse_start_tag<'a>(inner: &'a str, mut attrs: Vec<Attr<'a>>) -> Option<StartTag<'a>> {
    attrs.clear();
    let (name, mut rest, self_closing) = split_start_tag(inner)?;
    while !rest.is_empty() {
        let key_end = rest
            .find(|c: char| c == '=' || c.is_ascii_whitespace())
            .unwrap_or(rest.len());
        let attr_name = &rest[..key_end];
        if attr_name.is_empty() {
            break;
        }
        rest = skip_space(&rest[key_end..]);
        if let Some(after_eq) = rest.strip_prefix('=') {
            let after_eq = skip_space(after_eq);
            if let Some(after_quote) = after_eq.strip_prefix('"') {
                if let Some(close) = after_quote.find('"') {
                    attrs.push(Attr {
                        name: attr_name,
                        value: Some(&after_quote[..close]),
                    });
                    rest = skip_space(&after_quote[close + 1..]);
                } else {
                    attrs.push(Attr {
                        name: attr_name,
                        value: Some(after_quote),
                    });
                    break;
                }
            } else if let Some(after_quote) = after_eq.strip_prefix('\'') {
                if let Some(close) = after_quote.find('\'') {
                    attrs.push(Attr {
                        name: attr_name,
                        value: Some(&after_quote[..close]),
                    });
                    rest = skip_space(&after_quote[close + 1..]);
                } else {
                    attrs.push(Attr {
                        name: attr_name,
                        value: Some(after_quote),
                    });
                    break;
                }
            } else {
                let val_end = after_eq
                    .find(|c: char| c.is_ascii_whitespace())
                    .unwrap_or(after_eq.len());
                attrs.push(Attr {
                    name: attr_name,
                    value: Some(&after_eq[..val_end]),
                });
                rest = skip_space(&after_eq[val_end..]);
            }
        } else {
            attrs.push(Attr {
                name: attr_name,
                value: None,
            });
        }
    }

    Some(StartTag {
        name,
        attrs,
        self_closing,
    })
}

fn find_attr<'a>(attrs: &[Attr<'a>], name_lower: &str) -> Option<Option<&'a str>> {
    attrs
        .iter()
        .find(|a| a.name.eq_ignore_ascii_case(name_lower))
        .map(|a| a.value)
}

fn has_attr(attrs: &[Attr<'_>], name_lower: &str) -> bool {
    attrs
        .iter()
        .any(|a| a.name.eq_ignore_ascii_case(name_lower))
}

fn has_class(attrs: &[Attr<'_>], class_name: &str) -> bool {
    find_attr(attrs, "class")
        .flatten()
        .is_some_and(|classes| classes.split_ascii_whitespace().any(|c| c == class_name))
}

/// Which of the classes the pass acts on an element carries.
#[derive(Debug, Default)]
struct Classes {
    anchor: bool,
    footnote_backref: bool,
    footnote_definition: bool,
    footnote_label: bool,
    footnote_reference: bool,
    math: bool,
    math_display: bool,
    mermaid_canvas: bool,
    table_wrap: bool,
}

impl Classes {
    fn of(attrs: &[Attr<'_>]) -> Self {
        let mut classes = Self::default();
        let names = find_attr(attrs, "class").flatten().unwrap_or("");
        for name in names.split_ascii_whitespace() {
            match name {
                "anchor" => classes.anchor = true,
                "footnote-backref" => classes.footnote_backref = true,
                "footnote-definition" => classes.footnote_definition = true,
                "footnote-definition-label" => classes.footnote_label = true,
                "footnote-reference" => classes.footnote_reference = true,
                "math" => classes.math = true,
                "math-display" => classes.math_display = true,
                "mermaid-canvas" => classes.mermaid_canvas = true,
                "table-wrap" => classes.table_wrap = true,
                _ => {}
            }
        }
        classes
    }
}

/// Finds the closing `>` of a tag starting at `start` (where `bytes[start] == b'<'`),
/// respecting quoted attribute values.
fn find_tag_end(html: &str, start: usize) -> Option<usize> {
    let bytes = html.as_bytes();
    let mut i = start + 1;
    let mut quote: u8 = 0;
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

/// Finds the end of a raw-text element (`</script>` or `</style>`, case-insensitive).
fn find_raw_text_end(html: &str, from: usize, tag_lower: &str) -> Option<usize> {
    let bytes = html.as_bytes();
    let mut i = from;
    while i + 2 + tag_lower.len() < bytes.len() {
        if bytes[i] == b'<' && bytes[i + 1] == b'/' {
            let after_slash = i + 2;
            // Compared as bytes: the name's length may end inside a character.
            let name_slice = &bytes[after_slash..after_slash + tag_lower.len()];
            if name_slice.eq_ignore_ascii_case(tag_lower.as_bytes()) {
                let next_idx = after_slash + tag_lower.len();
                if let Some(&b) = bytes.get(next_idx) {
                    if b == b'>' || b.is_ascii_whitespace() {
                        if let Some(gt) = html[next_idx..].find('>') {
                            return Some(next_idx + gt + 1);
                        }
                    }
                }
            }
        }
        i += 1;
    }
    None
}

/// Finds the end of the `<svg>` or `<math>` subtree whose content starts at
/// `from`, just past the end tag that closes it, or the end of `html` when
/// nothing does. The subtree is copied as written, so only the tags that open
/// and close one matter; their attributes are never parsed.
fn find_foreign_end(html: &str, from: usize) -> usize {
    let is_foreign =
        |name: &str| name.eq_ignore_ascii_case("svg") || name.eq_ignore_ascii_case("math");
    let mut depth = 1usize;
    let mut i = from;
    let bytes = html.as_bytes();
    // Runs between tags are a character or two, so a plain scan beats `find`.
    while let Some(lt) = bytes[i..].iter().position(|&b| b == b'<').map(|at| i + at) {
        if cannot_matter(&bytes[lt + 1..]) {
            let Some(gt) = find_tag_end(html, lt) else {
                break;
            };
            i = gt + 1;
            continue;
        }
        let rest = &html[lt..];
        if let Some(comment) = rest.strip_prefix("<!--") {
            let Some(end) = comment.find("-->") else {
                break;
            };
            i = lt + 4 + end + 3;
            continue;
        }
        if rest.starts_with("<!") || rest.starts_with("<?") {
            let Some(end) = rest.find('>') else {
                break;
            };
            i = lt + end + 1;
            continue;
        }
        let Some(gt) = find_tag_end(html, lt) else {
            break;
        };
        i = gt + 1;
        let inner = &html[lt + 1..gt];
        if let Some(end_body) = inner.strip_prefix('/') {
            if is_foreign(end_tag_name(end_body)) {
                depth -= 1;
                if depth == 0 {
                    return i;
                }
            }
        } else if let Some((name, _, false)) = split_start_tag(inner) {
            if is_foreign(name) {
                depth += 1;
            } else if name.eq_ignore_ascii_case("script") || name.eq_ignore_ascii_case("style") {
                let Some(end) = find_raw_text_end(html, i, name) else {
                    break;
                };
                i = end;
            }
        }
    }
    html.len()
}

/// Whether what follows a `<` is a tag that plainly names something other than
/// `svg`, `math`, `script` or `style`, from its first two letters. That is
/// nearly every tag in a formula; the rest are read properly.
fn cannot_matter(after_lt: &[u8]) -> bool {
    let name = after_lt.strip_prefix(b"/").unwrap_or(after_lt);
    let letter = |at: usize| name.get(at).map_or(0, u8::to_ascii_lowercase);
    letter(0).is_ascii_alphabetic()
        && !matches!(
            [letter(0), letter(1)],
            [b's', b'v' | b'c' | b't'] | [b'm', b'a']
        )
}

/// The element an end tag names, from the text between `</` and `>`.
fn end_tag_name(end_body: &str) -> &str {
    // `trim` drops Unicode spaces too, which the split below does not.
    end_body
        .trim()
        .split_ascii_whitespace()
        .next()
        .unwrap_or("")
}

/// Quick scan for referenced footnote definition IDs when `footnote-definition`
/// is present, so definitions appearing before their references still receive
/// back-links and unreferenced definitions do not emit dangling links.
fn collect_referenced_footnotes(html: &str) -> HashSet<String> {
    let mut refs = HashSet::new();
    let bytes = html.as_bytes();
    let mut i = 0;
    let mut in_footnote_ref = false;

    while i < bytes.len() {
        let Some(lt_rel) = html[i..].find('<') else {
            break;
        };
        let lt = i + lt_rel;
        if html[lt..].starts_with("<!--") {
            i = html[lt + 4..]
                .find("-->")
                .map_or(bytes.len(), |e| lt + 4 + e + 3);
            continue;
        }
        let Some(gt) = find_tag_end(html, lt) else {
            break;
        };
        let inner = &html[lt + 1..gt];
        if let Some(end_name) = inner.strip_prefix('/') {
            let name = end_name
                .trim()
                .split_ascii_whitespace()
                .next()
                .unwrap_or("");
            if name.eq_ignore_ascii_case("sup") {
                in_footnote_ref = false;
            }
        } else if !inner.starts_with('!') && !inner.starts_with('?') {
            if let Some(tag) = parse_start_tag(inner, Vec::new()) {
                if tag.name.eq_ignore_ascii_case("sup")
                    && has_class(&tag.attrs, "footnote-reference")
                {
                    in_footnote_ref = true;
                } else if in_footnote_ref && tag.name.eq_ignore_ascii_case("a") {
                    if let Some(Some(href)) = find_attr(&tag.attrs, "href") {
                        if let Some(def_id) = href.strip_prefix('#') {
                            if !def_id.is_empty() {
                                refs.insert(decode_basic_entities(def_id));
                            }
                        }
                    }
                } else if tag.name.eq_ignore_ascii_case("script")
                    || tag.name.eq_ignore_ascii_case("style")
                {
                    let lower = tag.name.to_ascii_lowercase();
                    if let Some(end) = find_raw_text_end(html, gt + 1, &lower) {
                        i = end;
                        continue;
                    }
                }
            }
        }
        i = gt + 1;
    }

    refs
}

/// Element frame tracked on the streaming post-processor stack.
#[derive(Debug)]
struct OpenFrame<'a> {
    name_lower: Cow<'a, str>,
    is_table_wrap: bool,
    wrapped_table: bool,
    in_thead: bool,
    is_heading: bool,
    is_anchor: bool,
    is_footnote_ref: bool,
    is_footnote_def: bool,
    is_footnote_label: bool,
    footnote_def_id: Option<String>,
    footnote_label: String,
    has_backref: bool,
}

impl<'a> OpenFrame<'a> {
    fn new(name_lower: Cow<'a, str>) -> Self {
        Self {
            name_lower,
            is_table_wrap: false,
            wrapped_table: false,
            in_thead: false,
            is_heading: false,
            is_anchor: false,
            is_footnote_ref: false,
            is_footnote_def: false,
            is_footnote_label: false,
            footnote_def_id: None,
            footnote_label: String::new(),
            has_backref: false,
        }
    }
}

/// Writes a start tag with optional attribute replacements and additions.
///
/// Attribute values in `replacements` and `additions` MUST already be escaped
/// with [`escape_attr`].
fn write_rewritten_start_tag<W: Write>(
    writer: &mut W,
    tag: &StartTag<'_>,
    replacements: &[(&str, String)],
    additions: &[(&str, String)],
) -> io::Result<()> {
    writer.write_all(b"<")?;
    writer.write_all(tag.name.as_bytes())?;

    for attr in &tag.attrs {
        if let Some((_, new_val)) = replacements
            .iter()
            .find(|(k, _)| attr.name.eq_ignore_ascii_case(k))
        {
            writer.write_all(b" ")?;
            writer.write_all(attr.name.as_bytes())?;
            writer.write_all(b"=\"")?;
            writer.write_all(new_val.as_bytes())?;
            writer.write_all(b"\"")?;
        } else {
            writer.write_all(b" ")?;
            writer.write_all(attr.name.as_bytes())?;
            if let Some(val) = attr.value {
                writer.write_all(b"=\"")?;
                writer.write_all(val.as_bytes())?;
                writer.write_all(b"\"")?;
            }
        }
    }

    for (key, val) in additions {
        writer.write_all(b" ")?;
        writer.write_all(key.as_bytes())?;
        writer.write_all(b"=\"")?;
        writer.write_all(val.as_bytes())?;
        writer.write_all(b"\"")?;
    }

    if tag.self_closing {
        writer.write_all(b" />")?;
    } else {
        writer.write_all(b">")?;
    }
    Ok(())
}

/// Streams `html` through the WCAG 2.2 accessibility normalization pass and
/// writes the normalized HTML to `writer`.
///
/// Any `io::Error` returned by `writer` (such as `BoundedHTMLWriter` exceeding
/// `MAX_OUTPUT_BYTES`) immediately aborts post-processing and propagates.
pub fn normalize_html<W: Write>(html: &str, writer: &mut W) -> io::Result<()> {
    let referenced_footnotes = if html.contains("footnote-definition") {
        collect_referenced_footnotes(html)
    } else {
        HashSet::new()
    };

    let mut stack: Vec<OpenFrame> = Vec::new();
    let mut heading_texts: Vec<String> = Vec::new();
    let mut footnote_ref_counts: HashMap<String, usize> = HashMap::new();

    let bytes = html.as_bytes();
    let mut i = 0;
    // Everything before this has been written. Markup that needs no change is
    // left behind it and copied in one piece when something does.
    let mut copied = 0;
    // The last tag's attribute buffer, for the next one.
    let mut spare_attrs = Vec::new();

    while i < bytes.len() {
        let Some(lt_rel) = html[i..].find('<') else {
            let text = &html[i..];
            record_text(text, &mut stack, &mut heading_texts);
            break;
        };

        let lt = i + lt_rel;
        if lt > i {
            let text = &html[i..lt];
            record_text(text, &mut stack, &mut heading_texts);
        }

        // HTML comment: copy verbatim.
        if html[lt..].starts_with("<!--") {
            let end = html[lt + 4..]
                .find("-->")
                .map_or(bytes.len(), |e| lt + 4 + e + 3);
            i = end;
            continue;
        }

        // DOCTYPE or processing instruction: copy verbatim.
        if html[lt..].starts_with("<!") || html[lt..].starts_with("<?") {
            let end = html[lt..].find('>').map_or(bytes.len(), |e| lt + e + 1);
            i = end;
            continue;
        }

        let Some(gt) = find_tag_end(html, lt) else {
            // Unterminated `<`: copy remaining bytes verbatim.
            break;
        };

        let inner = &html[lt + 1..gt];

        if let Some(end_body) = inner.strip_prefix('/') {
            let end_name = ascii_lowercase(end_tag_name(end_body));

            // Pop matching frame if present on stack.
            if let Some(pos) = stack.iter().rposition(|f| f.name_lower == end_name) {
                let frame = stack.remove(pos);

                if frame.is_heading {
                    heading_texts.pop();
                }

                if frame.is_footnote_def && !frame.has_backref {
                    if let Some(def_id) = &frame.footnote_def_id {
                        if referenced_footnotes.contains(def_id) {
                            let label = normalize_whitespace(&decode_basic_entities(
                                if frame.footnote_label.trim().is_empty() {
                                    def_id
                                } else {
                                    &frame.footnote_label
                                },
                            ));
                            let escaped_ref_id = escape_attr(&format!("fnref-{def_id}"));
                            let escaped_label = escape_attr(&format!("Back to reference {label}"));
                            writer.write_all(&bytes[copied..lt])?;
                            copied = lt;
                            writer.write_all(b"<a class=\"footnote-backref\" href=\"#")?;
                            writer.write_all(escaped_ref_id.as_bytes())?;
                            writer.write_all(b"\" role=\"doc-backlink\" aria-label=\"")?;
                            writer.write_all(escaped_label.as_bytes())?;
                            writer.write_all("\">\u{21A9}</a>".as_bytes())?;
                        }
                    }
                }

                if end_name == "thead" {
                    if let Some(table_frame) =
                        stack.iter_mut().rev().find(|f| f.name_lower == "table")
                    {
                        table_frame.in_thead = false;
                    }
                }

                if frame.wrapped_table {
                    writer.write_all(&bytes[copied..=gt])?;
                    copied = gt + 1;
                    writer.write_all(b"</div>")?;
                }
            }

            i = gt + 1;
            continue;
        }

        // Start tag.
        let Some(tag) = parse_start_tag(inner, std::mem::take(&mut spare_attrs)) else {
            i = gt + 1;
            continue;
        };
        let name_lower = ascii_lowercase(tag.name);

        // Raw-text elements (<script>, <style>): emit start tag + body + end tag verbatim.
        if (name_lower == "script" || name_lower == "style") && !tag.self_closing {
            if let Some(end) = find_raw_text_end(html, gt + 1, &name_lower) {
                i = end;
                continue;
            }
            break;
        }

        // Foreign subtrees (<svg>, <math>): copy verbatim without modifying inner markup.
        if name_lower == "svg" || name_lower == "math" {
            let end = if tag.self_closing {
                gt + 1
            } else {
                find_foreign_end(html, gt + 1)
            };
            spare_attrs = tag.attrs;
            i = end;
            continue;
        }

        // Inside a heading, collect `alt` text from images as fallback accessible text.
        if name_lower == "img" && !heading_texts.is_empty() && !in_anchor(&stack) {
            if let Some(Some(alt)) = find_attr(&tag.attrs, "alt") {
                if let Some(buf) = heading_texts.last_mut() {
                    if !buf.is_empty() && !buf.ends_with(' ') {
                        buf.push(' ');
                    }
                    buf.push_str(alt);
                }
            }
        }

        let classes = Classes::of(&tag.attrs);
        let mut replacements: Vec<(&str, String)> = Vec::new();
        let mut additions: Vec<(&str, String)> = Vec::new();
        let mut wrapped_table = false;

        // 1. Table wrapping: wrap <table> in <div class="table-wrap" tabindex="0"> unless already wrapped.
        if name_lower == "table" && !tag.self_closing {
            let already_wrapped = stack.last().is_some_and(|f| f.is_table_wrap);
            if !already_wrapped {
                writer.write_all(&bytes[copied..lt])?;
                copied = lt;
                writer.write_all(b"<div class=\"table-wrap\" tabindex=\"0\">")?;
                wrapped_table = true;
            }
        }

        // 2. Table header scope: add scope="col" to <th> inside <thead>.
        if name_lower == "th" {
            let in_thead = stack
                .iter()
                .rev()
                .find(|f| f.name_lower == "table")
                .is_some_and(|f| f.in_thead);
            if in_thead && !has_attr(&tag.attrs, "scope") {
                additions.push(("scope", "col".to_owned()));
            }
        }

        // 3. Scrollable containers: <pre>, .math-display, .mermaid-canvas, .table-wrap.
        let is_table_wrap = name_lower == "div" && classes.table_wrap;
        if (name_lower == "pre" || classes.math_display || classes.mermaid_canvas || is_table_wrap)
            && !has_attr(&tag.attrs, "tabindex")
        {
            additions.push(("tabindex", "0".to_owned()));
        }

        // 4. Math container fallback labels (.math).
        if classes.math {
            if !has_attr(&tag.attrs, "role") {
                additions.push(("role", "math".to_owned()));
            }
            if !has_attr(&tag.attrs, "aria-label") {
                let label = find_attr(&tag.attrs, "data-latex")
                    .flatten()
                    .map(|raw| normalize_whitespace(&decode_basic_entities(raw)))
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| "Mathematical expression".to_owned());
                additions.push(("aria-label", escape_attr(&label)));
            }
        }

        // 5. Heading anchor links (<a class="anchor"> inside <h1>..<h6>).
        let is_anchor = name_lower == "a" && classes.anchor;
        if is_anchor && !heading_texts.is_empty() {
            let raw_heading = heading_texts.last().map(String::as_str).unwrap_or("");
            let plain_heading = normalize_whitespace(&decode_basic_entities(raw_heading));
            let label = if plain_heading.is_empty() {
                "Link to this section".to_owned()
            } else {
                format!("Link to section: {}", escape_attr(&plain_heading))
            };
            if has_attr(&tag.attrs, "aria-label") {
                replacements.push(("aria-label", label));
            } else {
                additions.push(("aria-label", label));
            }
        }

        // 6. Footnote references (<a href="#id"> inside <sup class="footnote-reference">).
        let is_footnote_ref = name_lower == "sup" && classes.footnote_reference;
        if name_lower == "a" && stack.iter().rev().any(|f| f.is_footnote_ref) {
            if let Some(Some(href)) = find_attr(&tag.attrs, "href") {
                if let Some(raw_def_id) = href.strip_prefix('#') {
                    if !raw_def_id.is_empty() {
                        let def_id = decode_basic_entities(raw_def_id);
                        let count = footnote_ref_counts.entry(def_id.clone()).or_insert(0);
                        *count += 1;
                        if !has_attr(&tag.attrs, "id") {
                            let ref_id = if *count == 1 {
                                format!("fnref-{def_id}")
                            } else {
                                format!("fnref-{def_id}-{count}")
                            };
                            additions.push(("id", escape_attr(&ref_id)));
                        }
                        if !has_attr(&tag.attrs, "role") {
                            additions.push(("role", "doc-noteref".to_owned()));
                        }
                        if !has_attr(&tag.attrs, "aria-label") {
                            additions
                                .push(("aria-label", escape_attr(&format!("Footnote {def_id}"))));
                        }
                    }
                }
            }
        }

        // 7. Footnote definitions (<div class="footnote-definition" id="...">).
        let is_footnote_def = name_lower == "div" && classes.footnote_definition;
        if is_footnote_def && !has_attr(&tag.attrs, "role") {
            additions.push(("role", "doc-footnote".to_owned()));
        }

        // Track if a footnote definition already contains a backref (for idempotency).
        if name_lower == "a" && classes.footnote_backref {
            if let Some(def_frame) = stack.iter_mut().rev().find(|f| f.is_footnote_def) {
                def_frame.has_backref = true;
            }
        }

        // An unmodified start tag stays in the run copied later.
        if !replacements.is_empty() || !additions.is_empty() {
            writer.write_all(&bytes[copied..lt])?;
            copied = gt + 1;
            write_rewritten_start_tag(writer, &tag, &replacements, &additions)?;
        }

        // Push frame for non-void, non-self-closing elements.
        if !tag.self_closing && !is_void_element(&name_lower) {
            if name_lower == "thead" {
                if let Some(table_frame) = stack.iter_mut().rev().find(|f| f.name_lower == "table")
                {
                    table_frame.in_thead = true;
                }
            }

            let is_heading = is_heading_tag(&name_lower);
            if is_heading {
                heading_texts.push(String::new());
            }

            let mut frame = OpenFrame::new(name_lower);
            frame.is_table_wrap = is_table_wrap;
            frame.wrapped_table = wrapped_table;
            frame.is_heading = is_heading;
            frame.is_anchor = is_anchor;
            frame.is_footnote_ref = is_footnote_ref;
            frame.is_footnote_def = is_footnote_def;
            frame.is_footnote_label = classes.footnote_label;
            if is_footnote_def {
                frame.footnote_def_id = find_attr(&tag.attrs, "id")
                    .flatten()
                    .map(decode_basic_entities);
            }
            stack.push(frame);
        }

        spare_attrs = tag.attrs;
        i = gt + 1;
    }

    writer.write_all(&bytes[copied..])
}

fn in_anchor(stack: &[OpenFrame<'_>]) -> bool {
    stack.iter().any(|f| f.is_anchor)
}

fn record_text(text: &str, stack: &mut [OpenFrame<'_>], heading_texts: &mut [String]) {
    if !heading_texts.is_empty() && !in_anchor(stack) {
        if let Some(buf) = heading_texts.last_mut() {
            buf.push_str(text);
        }
    }
    if stack.iter().any(|f| f.is_footnote_label) {
        if let Some(def_frame) = stack.iter_mut().rev().find(|f| f.is_footnote_def) {
            def_frame.footnote_label.push_str(text);
        }
    }
}

/// Normalizes an HTML string into a newly allocated `String`, enforcing
/// `max_bytes` so post-processing can never exceed memory ceilings.
pub fn normalize_html_bounded(html: &str, max_bytes: usize) -> io::Result<String> {
    let mut writer = crate::BoundedHTMLWriter::new(max_bytes, html.len().min(max_bytes));
    normalize_html(html, &mut writer)?;
    Ok(String::from_utf8(writer.into_bytes()).expect("a11y post-processor emitted invalid UTF-8"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skip_space_is_trim_start() {
        for text in [
            "",
            " ",
            "a",
            " a",
            "  a",
            "\ta",
            " \ta",
            "\u{b}a",
            " \u{b}a",
            "é",
            " é",
            "\u{a0}a",
            " \u{2003}a",
            "\u{85}",
            " \u{7f}",
            "\u{1f}a",
            "= \"b\"",
            " / ",
        ] {
            assert_eq!(skip_space(text), text.trim_start(), "{text:?}");
        }
    }

    #[test]
    fn attributes_of_one_tag_do_not_reach_the_next() {
        // The buffer is reused, across tags that are copied and rewritten.
        let html = "<span class=\"math\" role=\"math\" aria-label=\"x\"><math display=\"block\">\
                    <mi>x</mi></math></span><pre><code>y</code></pre><span class=\"math\">z</span>";
        assert_eq!(
            run(html),
            "<span class=\"math\" role=\"math\" aria-label=\"x\"><math display=\"block\">\
             <mi>x</mi></math></span><pre tabindex=\"0\"><code>y</code></pre>\
             <span class=\"math\" role=\"math\" aria-label=\"Mathematical expression\">z</span>"
        );
    }

    fn run(input: &str) -> String {
        normalize_html_bounded(input, 1024 * 1024).expect("normalize_html_bounded")
    }

    #[test]
    fn wraps_tables_and_adds_scope_col_idempotently() {
        let raw = "<table><thead><tr><th style=\"text-align: left\">A</th><th>B</th></tr></thead><tbody><tr><td>1</td><td>2</td></tr></tbody></table>";
        let once = run(raw);
        assert_eq!(
            once,
            "<div class=\"table-wrap\" tabindex=\"0\"><table><thead><tr><th style=\"text-align: left\" scope=\"col\">A</th><th scope=\"col\">B</th></tr></thead><tbody><tr><td>1</td><td>2</td></tr></tbody></table></div>"
        );
        assert_eq!(run(&once), once, "post-processor must be idempotent");
    }

    #[test]
    fn adds_tabindex_to_scrollable_containers_only_once() {
        let raw = "<pre><code>x &lt;table&gt;</code></pre><div class=\"mermaid-canvas\"><svg><text>&lt;pre&gt;</text></svg></div><span class=\"math math-display\" data-latex=\"x^2\"><math><msup><mi>x</mi><mn>2</mn></msup></math></span>";
        let once = run(raw);
        assert!(once.contains("<pre tabindex=\"0\"><code>x &lt;table&gt;</code></pre>"));
        assert!(once.contains("<div class=\"mermaid-canvas\" tabindex=\"0\"><svg><text>&lt;pre&gt;</text></svg></div>"));
        assert!(once.contains(
            "<span class=\"math math-display\" data-latex=\"x^2\" tabindex=\"0\" role=\"math\" aria-label=\"x^2\"><math><msup><mi>x</mi><mn>2</mn></msup></math></span>"
        ));
        assert_eq!(run(&once), once);
    }

    #[test]
    fn heading_anchor_gets_escaped_section_specific_aria_label() {
        let raw = "<h2 id=\"a-b\">A &amp; &quot;B&quot; <code>&lt;C&gt;</code><a class=\"anchor\" href=\"#a-b\" aria-label=\"Link to this section\">#</a></h2>";
        let once = run(raw);
        assert!(
            once.contains("aria-label=\"Link to section: A &amp; &quot;B&quot; &lt;C&gt;\""),
            "{once}"
        );
        assert_eq!(run(&once), once);
    }

    #[test]
    fn footnotes_get_noteref_and_backref_even_when_definition_precedes_reference() {
        let raw = "<div class=\"footnote-definition\" id=\"n1\"><sup class=\"footnote-definition-label\">1</sup><p>Body</p></div><p>Text<sup class=\"footnote-reference\"><a href=\"#n1\">1</a></sup></p>";
        let once = run(raw);
        assert!(once.contains("role=\"doc-footnote\""), "{once}");
        assert!(
            once.contains("<a class=\"footnote-backref\" href=\"#fnref-n1\" role=\"doc-backlink\" aria-label=\"Back to reference 1\">↩</a></div>"),
            "{once}"
        );
        assert!(
            once.contains("<a href=\"#n1\" id=\"fnref-n1\" role=\"doc-noteref\" aria-label=\"Footnote n1\">1</a>"),
            "{once}"
        );
        assert_eq!(run(&once), once);
    }

    #[test]
    fn escapes_hostile_math_latex_in_aria_label() {
        let raw = "<span class=\"math math-inline\" data-latex=\"&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;\"><math><mi>x</mi></math></span>";
        let once = run(raw);
        assert!(
            once.contains("aria-label=\"&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;\""),
            "{once}"
        );
        assert!(!once.contains("<script>"), "{once}");
    }

    #[test]
    fn enforces_max_output_bytes_during_post_processing() {
        let raw = "<table><thead><tr><th>A</th></tr></thead></table>";
        let err = normalize_html_bounded(raw, raw.len());
        assert!(err.is_err(), "expected bounded writer to reject overflow");
    }

    /// Formulas and diagrams are copied whole, so where one ends decides which
    /// tags after it are still looked at.
    #[test]
    fn copies_formulas_and_diagrams_verbatim_and_resumes_right_after_them() {
        for foreign in [
            "<svg></svg>",
            "<svg/>",
            "<math><mi>x</mi></math >",
            "<svg></\u{2028}svg>",
            "<SVG><table><pre></pre></table></sVg>",
            "<svg><g><svg x=\"1\"/><svg><math></math></svg></g></svg>",
            "<svg><!-- </svg> --><text a='</svg>'>x</text></svg>",
            "<svg><script>\"</svg><svg>\"</script></svg>",
            "<svg><STYLE>/* </svg> */</Style ></svg>",
            "<svg><![CDATA[</svg></svg>",
            "<svg><?pi </svg></svg>",
        ] {
            let input = format!("<p>{foreign}</p><pre>after</pre>");
            let expected = format!("<p>{foreign}</p><pre tabindex=\"0\">after</pre>");
            assert_eq!(run(&input), expected, "{foreign}");
        }
        // Nothing ends these, so the rest of the page is part of them.
        for open in ["<svg>", "<math><!--", "<svg><script>", "<svg><g a=\""] {
            let input = format!("<p>{open}</p><pre>after</pre>");
            assert_eq!(run(&input), input, "{open}");
        }
    }

    /// `</` in a script followed by a character that straddles the length of
    /// the element's name used to panic.
    #[test]
    fn raw_text_may_hold_any_character_after_an_end_tag_opener() {
        for raw in [
            "<script></aaaaé</script>",
            "<style></漢字</style><p>a</p>",
            "<svg><script></ab漢c</script></svg>",
        ] {
            assert_eq!(run(raw), raw);
        }
    }

    #[test]
    fn preserves_style_and_script_raw_text_verbatim() {
        let raw = "<style>table { color: red; } /* <pre> */</style><script>var s = \"<table>\";</script><table><thead><tr><th>H</th></tr></thead></table>";
        let once = run(raw);
        assert!(once.starts_with(
            "<style>table { color: red; } /* <pre> */</style><script>var s = \"<table>\";</script><div class=\"table-wrap\" tabindex=\"0\"><table>"
        ));
    }
}
