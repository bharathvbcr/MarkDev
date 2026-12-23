//! Accessible footnote tracking and endnotes rendering.
//!
//! Collects footnote references and definitions during HTML export so that:
//! - Every reference emits a labelled `role="doc-noteref"` link with a unique,
//!   prefixed `fnref-` ID pointing to a prefixed `fn-` target (preventing
//!   collisions with heading slugs or block IDs).
//! - Footnote definitions render at the end of the document inside a semantic
//!   `<section class="footnotes" role="doc-endnotes"><ol>` landmark with
//!   `role="doc-backlink"` return links.
//! - All emitted markup streams as `pulldown_cmark::Event` values into the
//!   caller's `BoundedHTMLWriter`, preserving output size ceilings and HTML
//!   escaping guarantees.

use std::collections::{HashMap, HashSet};

use pulldown_cmark::{CowStr, Event, TagEnd};

use crate::{escape_html, FragmentHeading};

/// Maximum buffered events across all footnote definitions in a single note,
/// preventing unbounded memory growth before streaming through
/// `BoundedHTMLWriter`.
const MAX_FOOTNOTE_EVENTS: usize = 65_536;

/// Maximum length of a sanitized footnote ID suffix.
const MAX_ID_LEN: usize = 64;

struct FootnoteEntry<'a> {
    id: String,
    number: Option<usize>,
    ref_ids: Vec<String>,
    definition: Option<Vec<Event<'a>>>,
    headings: Vec<FragmentHeading>,
    order: usize,
}

/// Tracks footnote references and definitions for a single note export.
pub(crate) struct FootnoteCollector<'a> {
    entries: Vec<FootnoteEntry<'a>>,
    label_to_index: HashMap<String, usize>,
    used_ids: HashSet<String>,
    next_number: usize,
    total_events: usize,
}

impl<'a> FootnoteCollector<'a> {
    pub(crate) fn new() -> Self {
        Self {
            entries: Vec::new(),
            label_to_index: HashMap::new(),
            used_ids: HashSet::new(),
            next_number: 1,
            total_events: 0,
        }
    }

    /// Registers a footnote reference and returns its accessible HTML markup.
    pub(crate) fn reference(&mut self, label: &str) -> String {
        let index = self.entry_index(label);
        let entry = &mut self.entries[index];
        let number = match entry.number {
            Some(existing) => existing,
            None => {
                let assigned = self.next_number;
                self.next_number += 1;
                entry.number = Some(assigned);
                assigned
            }
        };
        let occurrence = entry.ref_ids.len() + 1;
        let ref_id = if occurrence == 1 {
            format!("fnref-{}", entry.id)
        } else {
            format!("fnref-{}-{occurrence}", entry.id)
        };
        entry.ref_ids.push(ref_id.clone());

        let fn_id = escape_html(&entry.id);
        let escaped_ref_id = escape_html(&ref_id);
        format!(
            "<sup class=\"footnote-reference\"><a href=\"#fn-{fn_id}\" id=\"{escaped_ref_id}\" role=\"doc-noteref\" aria-label=\"Footnote {number}\">{number}</a></sup>"
        )
    }

    /// Whether a definition for `label` has already been recorded.
    pub(crate) fn has_definition(&self, label: &str) -> bool {
        self.label_to_index
            .get(label)
            .is_some_and(|&index| self.entries[index].definition.is_some())
    }

    /// Stores the processed events and headings of a footnote definition.
    pub(crate) fn define(
        &mut self,
        label: &str,
        events: Vec<Event<'a>>,
        headings: Vec<FragmentHeading>,
    ) {
        let index = self.entry_index(label);
        let entry = &mut self.entries[index];
        if entry.definition.is_some() {
            return;
        }
        let remaining = MAX_FOOTNOTE_EVENTS.saturating_sub(self.total_events);
        let (bounded, bounded_headings) = if events.len() <= remaining {
            (events, headings)
        } else {
            (Vec::new(), Vec::new())
        };
        self.total_events = self.total_events.saturating_add(bounded.len());
        entry.definition = Some(bounded);
        entry.headings = bounded_headings;
    }

    /// Consumes collected definitions and produces the `<section role="doc-endnotes">`
    /// event stream and any headings inside those definitions in emitted order.
    pub(crate) fn into_endnotes_events(self) -> (Vec<Event<'a>>, Vec<FragmentHeading>) {
        let mut defined: Vec<FootnoteEntry<'a>> = self
            .entries
            .into_iter()
            .filter(|entry| entry.definition.is_some())
            .collect();
        if defined.is_empty() {
            return (Vec::new(), Vec::new());
        }
        // Referenced definitions appear first in reference order; unreferenced
        // definitions follow in document order.
        defined.sort_by_key(|entry| {
            (
                entry.number.is_none(),
                entry.number.unwrap_or(usize::MAX),
                entry.order,
            )
        });

        let mut out = Vec::with_capacity(defined.len() * 6 + 2);
        let mut headings = Vec::new();
        out.push(Event::Html(CowStr::Borrowed(
            "<section class=\"footnotes\" role=\"doc-endnotes\" aria-label=\"Footnotes\">\n<ol>\n",
        )));

        for entry in defined {
            headings.extend(entry.headings);
            let fn_id = escape_html(&entry.id);
            out.push(Event::Html(CowStr::Boxed(
                format!(
                    "<li id=\"fn-{fn_id}\" class=\"footnote-definition\" role=\"doc-footnote\">\n"
                )
                .into_boxed_str(),
            )));

            let backlinks = format_backlinks(entry.number, &entry.ref_ids);
            let mut body = entry.definition.unwrap_or_default();
            if !backlinks.is_empty() && matches!(body.last(), Some(Event::End(TagEnd::Paragraph))) {
                let closing_p = body.pop().expect("checked last");
                out.extend(body);
                out.push(Event::Html(CowStr::Boxed(
                    format!(" {backlinks}").into_boxed_str(),
                )));
                out.push(closing_p);
            } else {
                out.extend(body);
                if !backlinks.is_empty() {
                    out.push(Event::Html(CowStr::Boxed(
                        format!("{backlinks}\n").into_boxed_str(),
                    )));
                }
            }

            out.push(Event::Html(CowStr::Borrowed("</li>\n")));
        }

        out.push(Event::Html(CowStr::Borrowed("</ol>\n</section>\n")));
        (out, headings)
    }

    fn entry_index(&mut self, label: &str) -> usize {
        if let Some(&index) = self.label_to_index.get(label) {
            return index;
        }
        let id = self.allocate_id(label);
        let order = self.entries.len();
        self.entries.push(FootnoteEntry {
            id,
            number: None,
            ref_ids: Vec::new(),
            definition: None,
            headings: Vec::new(),
            order,
        });
        self.label_to_index.insert(label.to_owned(), order);
        order
    }

    fn allocate_id(&mut self, label: &str) -> String {
        let base = sanitize_id(label);
        if self.used_ids.insert(base.clone()) {
            return base;
        }
        let mut suffix = 2usize;
        loop {
            let candidate = format!("{base}-{suffix}");
            if self.used_ids.insert(candidate.clone()) {
                return candidate;
            }
            suffix += 1;
        }
    }
}

fn format_backlinks(number: Option<usize>, ref_ids: &[String]) -> String {
    if ref_ids.is_empty() {
        return String::new();
    }
    let num = number.unwrap_or(0);
    let multiple = ref_ids.len() > 1;
    let mut html = String::new();
    for (idx, ref_id) in ref_ids.iter().enumerate() {
        if idx > 0 {
            html.push(' ');
        }
        let escaped_ref = escape_html(ref_id);
        let aria = if multiple {
            format!("Back to reference {num}.{}", idx + 1)
        } else {
            format!("Back to reference {num}")
        };
        html.push_str(&format!(
            "<a href=\"#{escaped_ref}\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"{aria}\">↩</a>"
        ));
    }
    html
}

fn sanitize_id(label: &str) -> String {
    let mut out = String::with_capacity(label.len().min(MAX_ID_LEN));
    let mut last_dash = false;
    for ch in label.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' || ch == '-' {
            if out.len() >= MAX_ID_LEN {
                break;
            }
            out.push(ch);
            last_dash = ch == '-';
        } else if !last_dash && !out.is_empty() && out.len() < MAX_ID_LEN {
            out.push('-');
            last_dash = true;
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "note".to_owned()
    } else {
        trimmed.to_owned()
    }
}

#[cfg(test)]
mod tests {
    use pulldown_cmark::{html, CowStr, Event, Tag, TagEnd};

    use super::FootnoteCollector;

    fn render_events(events: Vec<Event<'_>>) -> String {
        let mut out = String::new();
        html::push_html(&mut out, events.into_iter());
        out
    }

    #[test]
    fn emits_prefixed_ids_noteref_and_endnotes_with_backlinks() {
        let mut collector = FootnoteCollector::new();
        let ref_html = collector.reference("1");
        assert_eq!(
            ref_html,
            "<sup class=\"footnote-reference\"><a href=\"#fn-1\" id=\"fnref-1\" role=\"doc-noteref\" aria-label=\"Footnote 1\">1</a></sup>"
        );

        collector.define(
            "1",
            vec![
                Event::Start(Tag::Paragraph),
                Event::Text(CowStr::Borrowed("First note.")),
                Event::End(TagEnd::Paragraph),
            ],
            Vec::new(),
        );

        let (events, headings) = collector.into_endnotes_events();
        assert!(headings.is_empty());
        let endnotes = render_events(events);
        assert!(endnotes.contains(
            "<section class=\"footnotes\" role=\"doc-endnotes\" aria-label=\"Footnotes\">\n<ol>\n"
        ));
        assert!(endnotes
            .contains("<li id=\"fn-1\" class=\"footnote-definition\" role=\"doc-footnote\">\n"));
        assert!(endnotes.contains(
            "<p>First note. <a href=\"#fnref-1\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"Back to reference 1\">↩</a></p>"
        ));
        assert!(endnotes.ends_with("</li>\n</ol>\n</section>\n"));
    }

    #[test]
    fn repeated_references_get_unique_ref_ids_and_multiple_backlinks() {
        let mut collector = FootnoteCollector::new();
        let first = collector.reference("src");
        let second = collector.reference("src");
        assert!(first.contains("id=\"fnref-src\""));
        assert!(first.contains("aria-label=\"Footnote 1\""));
        assert!(second.contains("id=\"fnref-src-2\""));
        assert!(second.contains("aria-label=\"Footnote 1\""));

        collector.define(
            "src",
            vec![
                Event::Start(Tag::Paragraph),
                Event::Text(CowStr::Borrowed("Shared source.")),
                Event::End(TagEnd::Paragraph),
            ],
            Vec::new(),
        );

        let (events, _) = collector.into_endnotes_events();
        let endnotes = render_events(events);
        assert!(endnotes.contains("href=\"#fnref-src\""));
        assert!(endnotes.contains("aria-label=\"Back to reference 1.1\""));
        assert!(endnotes.contains("href=\"#fnref-src-2\""));
        assert!(endnotes.contains("aria-label=\"Back to reference 1.2\""));
    }

    #[test]
    fn colliding_and_hostile_labels_sanitize_safely_without_id_collisions() {
        let mut collector = FootnoteCollector::new();
        let a = collector.reference("a b");
        let b = collector.reference("a-b");
        let hostile = collector.reference("\"><script>");
        assert!(a.contains("href=\"#fn-a-b\""));
        assert!(b.contains("href=\"#fn-a-b-2\""));
        assert!(!hostile.contains("<script>"));
        assert!(hostile.contains("href=\"#fn-script\""));
    }

    #[test]
    fn empty_collector_emits_no_endnotes_section() {
        let collector = FootnoteCollector::new();
        let (events, headings) = collector.into_endnotes_events();
        assert!(events.is_empty());
        assert!(headings.is_empty());
    }
}
