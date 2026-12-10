//! Contracts for [`Dialect::StrictGfm`] vs [`Dialect::ObsidianVault`] across
//! `markdev-md` and `markdev-html`.

use markdev::html::{
    render_document_with_options, render_fragment, Dialect, ExportOptions, FileAccess,
};
use markdev::md::{model::SpanKind, parse_checked_with_dialect, Document, Reparse};

#[test]
fn defaults_preserve_obsidian_vault_dialect() {
    assert_eq!(Dialect::default(), Dialect::ObsidianVault);
    assert_eq!(ExportOptions::default().dialect, Dialect::ObsidianVault);
    let doc = Document::try_from_str("# Hello").expect("parse");
    assert_eq!(doc.dialect(), Dialect::ObsidianVault);
}

#[test]
fn strict_gfm_parser_skips_obsidian_spans_and_wikilinks() {
    let source = "\
A paragraph with #tag, ==highlight==, %%comment%%, ^[inline note], [[WikiPage]], and text ^block-id

- [/] custom task
- [-] cancelled task
- [x] standard done
- [ ] standard open
";
    let parsed = parse_checked_with_dialect(source, Dialect::StrictGfm).expect("strict parse");

    let has_kind = |kind: SpanKind| parsed.spans.iter().any(|s| s.kind == kind as u16);
    assert!(
        !has_kind(SpanKind::Tag),
        "StrictGfm must not emit Tag spans"
    );
    assert!(
        !has_kind(SpanKind::Comment),
        "StrictGfm must not emit Comment spans"
    );
    assert!(
        !has_kind(SpanKind::Highlight),
        "StrictGfm must not emit Highlight spans"
    );
    assert!(
        !has_kind(SpanKind::Link),
        "StrictGfm must not parse [[WikiPage]] as a link"
    );

    // Only standard `- [x]` and `- [ ]` task markers are emitted (2 total, not 4).
    let task_markers: Vec<_> = parsed
        .spans
        .iter()
        .filter(|s| s.kind == SpanKind::TaskMarker as u16)
        .collect();
    assert_eq!(
        task_markers.len(),
        2,
        "StrictGfm must only emit standard GFM task markers, got {task_markers:?}"
    );
}

#[test]
fn document_retains_strict_gfm_dialect_across_full_reparse() {
    let mut doc = Document::try_from_str_with_dialect("Initial paragraph.\n", Dialect::StrictGfm)
        .expect("parse");
    assert_eq!(doc.dialect(), Dialect::StrictGfm);

    // Insert Obsidian syntax with a newline to force a full reparse.
    let end = doc.text().len();
    let reparse = doc.replace(
        end..end,
        "\nParagraph with #tag ==highlight== %%comment%% [[Note]]\n- [/] custom\n",
    );
    assert_eq!(reparse, Reparse::Full);
    assert_eq!(doc.dialect(), Dialect::StrictGfm);

    let spans = &doc.result().spans;
    assert!(
        !spans.iter().any(|s| matches!(
            s.kind,
            k if k == SpanKind::Tag as u16
                || k == SpanKind::Comment as u16
                || k == SpanKind::Highlight as u16
                || k == SpanKind::Link as u16
                || k == SpanKind::TaskMarker as u16
        )),
        "Full reparse must preserve StrictGfm dialect; got spans: {spans:?}"
    );
}

#[test]
fn strict_gfm_fragment_preserves_obsidian_tokens_literally() {
    let source = "\
# Heading ^head-id

Keep %%literal comment%% intact.

Trailing ^block-id stays literal.

Inline ^[note text] stays literal.

Literal #tag and ==not highlighted== and [[Not a Link]].

- [/] custom status stays literal
- [x] standard done
- [ ] standard open

![caption|300](img.png)

| Col A | Col B |
| ----- | ----: |
| ~~old~~ | ref[^1] |

> [!NOTE]
> Standard GitHub alert.

> [!CAUTION]
> Caution alert.

[^1]: Standard GFM footnote.
";

    let frag = render_fragment(
        source,
        &ExportOptions {
            file_access: FileAccess::None,
            dialect: Dialect::StrictGfm,
            ..Default::default()
        },
    )
    .expect("render strict gfm");

    let html = &frag.html;

    // Obsidian-only constructs remain literal prose.
    assert!(
        html.contains("%%literal comment%%"),
        "comment was stripped: {html}"
    );
    assert!(html.contains("^block-id"), "block-id was stripped: {html}");
    assert!(
        !html.contains("class=\"block-id\""),
        "block-id anchor should not be emitted: {html}"
    );
    assert!(
        html.contains("^[note text]"),
        "inline footnote was rewritten: {html}"
    );
    assert!(html.contains("#tag"), "tag text missing: {html}");
    assert!(
        !html.contains("class=\"tag\""),
        "tag pill should not be wrapped: {html}"
    );
    assert!(
        html.contains("==not highlighted=="),
        "highlight was rewritten: {html}"
    );
    assert!(
        !html.contains("<mark>"),
        "<mark> should not be emitted: {html}"
    );
    assert!(
        html.contains("[[Not a Link]]"),
        "wikilink was rewritten: {html}"
    );
    assert!(
        html.contains("[/] custom status stays literal"),
        "custom task was rewritten: {html}"
    );
    assert!(
        !html.contains("data-task=\"/\""),
        "custom task checkbox should not be emitted: {html}"
    );
    assert!(
        html.contains("alt=\"caption|300\""),
        "image alt size suffix was stripped: {html}"
    );
    assert!(
        !html.contains("width=\"300\""),
        "image width attribute should not be emitted: {html}"
    );

    // Heading outline retains trailing `^head-id` in StrictGfm.
    assert_eq!(frag.headings.len(), 1);
    assert_eq!(frag.headings[0].text, "Heading ^head-id");
    assert!(
        html.contains("Heading ^head-id"),
        "heading text mutated: {html}"
    );

    // Standard GFM constructs still render.
    assert!(html.contains("<table>"), "GFM table failed: {html}");
    assert!(
        html.contains("<del>old</del>"),
        "GFM strikethrough failed: {html}"
    );
    assert!(
        html.contains("type=\"checkbox\" checked=\"\""),
        "standard [x] failed: {html}"
    );
    assert!(
        html.contains("Standard GFM footnote."),
        "standard footnote failed: {html}"
    );
    assert!(
        html.contains("data-callout=\"note\""),
        "GitHub NOTE alert failed: {html}"
    );
    assert!(
        html.contains("data-callout=\"caution\""),
        "GitHub CAUTION alert failed: {html}"
    );
}

#[test]
fn strict_gfm_document_export_preserves_literal_prose_while_default_keeps_obsidian() {
    let source = "Keep %%visible%% and #tag and ![pic|200](a.png) and ^ref\n";

    let strict_doc = render_document_with_options(
        source,
        "Portable",
        &ExportOptions {
            file_access: FileAccess::None,
            dialect: Dialect::StrictGfm,
            ..Default::default()
        },
    )
    .expect("strict export");
    assert!(strict_doc.contains("%%visible%%"));
    assert!(strict_doc.contains("alt=\"pic|200\""));
    assert!(!strict_doc.contains("class=\"tag\""));
    assert!(!strict_doc.contains("class=\"block-id\""));

    let obsidian_doc = render_document_with_options(
        source,
        "Vault",
        &ExportOptions {
            file_access: FileAccess::None,
            ..Default::default()
        },
    )
    .expect("obsidian export");
    assert!(!obsidian_doc.contains("%%visible%%"));
    assert!(obsidian_doc.contains("class=\"tag\""));
    assert!(obsidian_doc.contains("width=\"200\""));
    assert!(obsidian_doc.contains("class=\"block-id\""));
}
