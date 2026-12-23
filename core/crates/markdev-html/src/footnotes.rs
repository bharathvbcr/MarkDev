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

use std::collections::{hash_map::Entry, HashMap};

use pulldown_cmark::{CowStr, Event, TagEnd};

use crate::{escape_html, FragmentHeading};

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
    /// Entry index per [`label_key`].
    label_to_index: HashMap<String, usize>,
    /// Next suffix to try per sanitized label, so many labels that sanitize to
    /// the same ID do not probe from the start each time.
    next_suffix: HashMap<String, usize>,
    next_number: usize,
}

impl<'a> FootnoteCollector<'a> {
    pub(crate) fn new() -> Self {
        Self {
            entries: Vec::new(),
            label_to_index: HashMap::new(),
            next_suffix: HashMap::new(),
            next_number: 1,
        }
    }

    /// Registers a footnote reference and returns its accessible HTML markup.
    ///
    /// `slugs` holds every ID the note has claimed so far. Footnote IDs are
    /// checked against it and added to it, so neither an earlier nor a later
    /// heading can share one.
    pub(crate) fn reference(&mut self, label: &str, slugs: &mut HashMap<String, usize>) -> String {
        let index = self.entry_index(label, slugs);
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
        let mut ref_id = if occurrence == 1 {
            format!("fnref-{}", entry.id)
        } else {
            format!("fnref-{}-{occurrence}", entry.id)
        };
        // The second `[^a]` and the first `[^a-2]` both ask for `fnref-a-2`.
        while slugs.contains_key(&ref_id) {
            ref_id.push_str("-r");
        }
        slugs.insert(ref_id.clone(), 1);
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
            .get(&label_key(label))
            .is_some_and(|&index| self.entries[index].definition.is_some())
    }

    /// Stores the processed events and headings of a footnote definition.
    pub(crate) fn define(
        &mut self,
        label: &str,
        events: Vec<Event<'a>>,
        headings: Vec<FragmentHeading>,
        slugs: &mut HashMap<String, usize>,
    ) {
        let index = self.entry_index(label, slugs);
        let entry = &mut self.entries[index];
        if entry.definition.is_some() {
            return;
        }
        entry.definition = Some(events);
        entry.headings = headings;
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

    fn entry_index(&mut self, label: &str, slugs: &mut HashMap<String, usize>) -> usize {
        let key = label_key(label);
        if let Some(&index) = self.label_to_index.get(&key) {
            return index;
        }
        let id = self.allocate_id(label, slugs);
        let order = self.entries.len();
        self.entries.push(FootnoteEntry {
            id,
            number: None,
            ref_ids: Vec::new(),
            definition: None,
            headings: Vec::new(),
            order,
        });
        self.label_to_index.insert(key, order);
        order
    }

    /// A label's ID suffix, unique among the note's footnotes and headings.
    fn allocate_id(&mut self, label: &str, slugs: &mut HashMap<String, usize>) -> String {
        let base = sanitize_id(label);
        let suffix = self.next_suffix.entry(base.clone()).or_insert(1);
        loop {
            let candidate = if *suffix == 1 {
                base.clone()
            } else {
                format!("{base}-{suffix}")
            };
            *suffix += 1;
            let definition_id = format!("fn-{candidate}");
            if let Entry::Vacant(slot) = slugs.entry(definition_id) {
                slot.insert(1);
                return candidate;
            }
        }
    }
}

/// The form a label is matched in. The parser ignores case, so `[^Note]` and
/// `[^note]:` must find the same entry.
fn label_key(label: &str) -> String {
    label.to_lowercase()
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
        // Several return links in a row are told apart by a visible number.
        let ordinal = if multiple {
            format!("<sup>{}</sup>", idx + 1)
        } else {
            String::new()
        };
        html.push_str(&format!(
            "<a href=\"#{escaped_ref}\" class=\"footnote-backref\" role=\"doc-backlink\" aria-label=\"{aria}\">↩{ordinal}</a>"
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
    use std::collections::HashMap;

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
        let mut slugs = HashMap::new();
        let ref_html = collector.reference("1", &mut slugs);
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
            &mut slugs,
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
        let mut slugs = HashMap::new();
        let first = collector.reference("src", &mut slugs);
        let second = collector.reference("src", &mut slugs);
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
            &mut slugs,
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
        let mut slugs = HashMap::new();
        let a = collector.reference("a b", &mut slugs);
        let b = collector.reference("a-b", &mut slugs);
        let hostile = collector.reference("\"><script>", &mut slugs);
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

    #[test]
    fn repeated_references_and_suffixed_labels_never_share_an_id() {
        let mut collector = FootnoteCollector::new();
        let mut slugs = HashMap::new();
        collector.reference("a", &mut slugs);
        let repeated = collector.reference("a", &mut slugs);
        let suffixed = collector.reference("a-2", &mut slugs);
        assert!(repeated.contains("id=\"fnref-a-2\""), "{repeated}");
        assert!(suffixed.contains("id=\"fnref-a-2-r\""), "{suffixed}");
    }
}
