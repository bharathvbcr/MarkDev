//! Shared cross-surface conformance corpus parity harness.
//!
//! Reads every JSON fixture under `core/tests/fixtures/spec_corpus/` and
//! verifies identical behavior across:
//! - one-shot `parse_checked_with_extensions`
//! - incremental `Document::try_from_str_with_extensions` + edit replay
//! - standalone HTML `render_document_with_options`
//! - (when `ffi` is enabled) `md_parse`, `md_document_new`, and `md_html_render`
//!
//! The exact same fixture directory is loaded by `MarkDevKitTests` in
//! `app/Tests/SpecConformanceCorpusTests.swift`.

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;

use serde::Deserialize;

use markdev::html::{render_document_with_options, DialectPolicy, ExportOptions, FileAccess};
use markdev::md::{
    parse_checked_with_extensions, BlockDescriptor, BlockKind, Document, ParseResult, SpanKind,
    StyleSpan, SyntaxExtensions,
};

#[derive(Debug, Deserialize)]
struct CorpusFixture {
    id: String,
    category: String,
    markdown: String,
    #[serde(default)]
    incremental_edits: Vec<IncrementalEdit>,
    strict_gfm: DialectExpectation,
    obsidian_vault: DialectExpectation,
}

#[derive(Debug, Deserialize)]
struct IncrementalEdit {
    utf16_start: u32,
    utf16_length: u32,
    replacement: String,
}

#[derive(Debug, Deserialize)]
struct DialectExpectation {
    span_kind_counts: BTreeMap<String, usize>,
    block_kind_counts: BTreeMap<String, usize>,
    html_contains: Vec<String>,
    html_excludes: Vec<String>,
}

fn load_corpus() -> Vec<CorpusFixture> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests")
        .join("fixtures")
        .join("spec_corpus");
    let mut files: Vec<PathBuf> = fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("cannot read {}: {e}", dir.display()))
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "json"))
        .collect();
    files.sort();
    assert!(
        !files.is_empty(),
        "spec_corpus directory {} must contain at least one JSON fixture",
        dir.display()
    );

    let mut fixtures = Vec::new();
    for file in files {
        let raw = fs::read_to_string(&file)
            .unwrap_or_else(|e| panic!("cannot read {}: {e}", file.display()));
        let parsed: Vec<CorpusFixture> = serde_json::from_str(&raw)
            .unwrap_or_else(|e| panic!("invalid JSON in {}: {e}", file.display()));
        fixtures.extend(parsed);
    }
    fixtures
}

fn span_kind_name(kind: u16) -> &'static str {
    match kind {
        x if x == SpanKind::Emphasis as u16 => "emphasis",
        x if x == SpanKind::Strong as u16 => "strong",
        x if x == SpanKind::Strikethrough as u16 => "strikethrough",
        x if x == SpanKind::Superscript as u16 => "superscript",
        x if x == SpanKind::Subscript as u16 => "subscript",
        x if x == SpanKind::InlineCode as u16 => "inlineCode",
        x if x == SpanKind::Link as u16 => "link",
        x if x == SpanKind::WikiLink as u16 => "wikiLink",
        x if x == SpanKind::Image as u16 => "image",
        x if x == SpanKind::InlineMath as u16 => "inlineMath",
        x if x == SpanKind::Heading as u16 => "heading",
        x if x == SpanKind::TaskMarker as u16 => "taskMarker",
        x if x == SpanKind::FootnoteReference as u16 => "footnoteReference",
        x if x == SpanKind::Tag as u16 => "tag",
        x if x == SpanKind::Highlight as u16 => "highlight",
        x if x == SpanKind::InlineHtml as u16 => "inlineHTML",
        x if x == SpanKind::Comment as u16 => "comment",
        x if x == SpanKind::InlineFootnote as u16 => "inlineFootnote",
        other => panic!("unknown SpanKind discriminant: {other}"),
    }
}

fn block_kind_name(kind: u16) -> &'static str {
    match kind {
        x if x == BlockKind::Paragraph as u16 => "paragraph",
        x if x == BlockKind::Heading as u16 => "heading",
        x if x == BlockKind::CodeBlock as u16 => "codeBlock",
        x if x == BlockKind::MermaidBlock as u16 => "mermaidBlock",
        x if x == BlockKind::MathBlock as u16 => "mathBlock",
        x if x == BlockKind::Table as u16 => "table",
        x if x == BlockKind::TableHead as u16 => "tableHead",
        x if x == BlockKind::TableRow as u16 => "tableRow",
        x if x == BlockKind::TableCell as u16 => "tableCell",
        x if x == BlockKind::BlockQuote as u16 => "blockQuote",
        x if x == BlockKind::Callout as u16 => "callout",
        x if x == BlockKind::List as u16 => "list",
        x if x == BlockKind::ListItem as u16 => "listItem",
        x if x == BlockKind::Rule as u16 => "rule",
        x if x == BlockKind::Frontmatter as u16 => "frontmatter",
        x if x == BlockKind::FootnoteDefinition as u16 => "footnoteDefinition",
        x if x == BlockKind::HtmlBlock as u16 => "htmlBlock",
        x if x == BlockKind::DefinitionList as u16 => "definitionList",
        x if x == BlockKind::DefinitionListTitle as u16 => "definitionListTitle",
        x if x == BlockKind::DefinitionListDefinition as u16 => "definitionListDefinition",
        x if x == BlockKind::LinkReferenceDefinition as u16 => "linkReferenceDefinition",
        other => panic!("unknown BlockKind discriminant: {other}"),
    }
}

fn count_spans(spans: &[StyleSpan]) -> BTreeMap<String, usize> {
    let mut map = BTreeMap::new();
    for span in spans {
        *map.entry(span_kind_name(span.kind).to_owned()).or_insert(0) += 1;
    }
    map
}

fn count_blocks(blocks: &[BlockDescriptor]) -> BTreeMap<String, usize> {
    let mut map = BTreeMap::new();
    for block in blocks {
        *map.entry(block_kind_name(block.kind).to_owned())
            .or_insert(0) += 1;
    }
    map
}

fn extract_main_body(html: &str) -> &str {
    let start = html
        .find("<main>")
        .map(|idx| idx + "<main>".len())
        .unwrap_or(0);
    let end = html[start..]
        .find("</main>")
        .map(|offset| start + offset)
        .unwrap_or(html.len());
    &html[start..end]
}

fn verify_fixture_mode(
    fixture: &CorpusFixture,
    mode_name: &str,
    extensions: SyntaxExtensions,
    expected: &DialectExpectation,
) {
    // 1. One-shot parser
    let parsed = parse_checked_with_extensions(&fixture.markdown, extensions)
        .unwrap_or_else(|e| panic!("{} ({mode_name}) parse failed: {e:?}", fixture.id));
    assert_eq!(
        count_spans(&parsed.spans),
        expected.span_kind_counts,
        "{} ({mode_name}) span_kind_counts mismatch",
        fixture.id
    );
    assert_eq!(
        count_blocks(&parsed.blocks),
        expected.block_kind_counts,
        "{} ({mode_name}) block_kind_counts mismatch",
        fixture.id
    );

    // 2. Incremental document + edit replay
    let mut doc = Document::try_from_str_with_extensions(&fixture.markdown, extensions)
        .unwrap_or_else(|e| {
            panic!(
                "{} ({mode_name}) Document::try_from_str failed: {e:?}",
                fixture.id
            )
        });
    assert_parse_equal(&parsed, doc.result(), &fixture.id, mode_name);

    for (step, edit) in fixture.incremental_edits.iter().enumerate() {
        let start_byte = doc.byte_offset(edit.utf16_start);
        let end_byte = doc.byte_offset(edit.utf16_start + edit.utf16_length);
        let _ = doc.replace(start_byte..end_byte, &edit.replacement);
        let full = parse_checked_with_extensions(doc.text(), extensions).unwrap_or_else(|e| {
            panic!(
                "{} ({mode_name}) full reparse after edit {step} failed: {e:?}",
                fixture.id
            )
        });
        assert_parse_equal(&full, doc.result(), &fixture.id, mode_name);
    }

    // 3. Standalone HTML export
    let html = render_document_with_options(
        &fixture.markdown,
        &fixture.id,
        &ExportOptions {
            dialect_policy: DialectPolicy::Explicit(extensions),
            file_access: FileAccess::None,
            ..Default::default()
        },
    )
    .unwrap_or_else(|e| panic!("{} ({mode_name}) HTML render failed: {e:?}", fixture.id));
    let html_body = extract_main_body(&html);
    for needle in &expected.html_contains {
        assert!(
            html_body.contains(needle),
            "{} ({mode_name}) HTML <main> missing `{needle}`:\n{html_body}",
            fixture.id
        );
    }
    for forbidden in &expected.html_excludes {
        assert!(
            !html_body.contains(forbidden),
            "{} ({mode_name}) HTML <main> unexpectedly contained `{forbidden}`:\n{html_body}",
            fixture.id
        );
    }

    // 4. C FFI options-struct parity (when `ffi` feature is enabled)
    #[cfg(feature = "ffi")]
    verify_ffi_mode(fixture, mode_name, extensions, &parsed, &html);
}

#[cfg(feature = "ffi")]
fn verify_ffi_mode(
    fixture: &CorpusFixture,
    mode_name: &str,
    extensions: SyntaxExtensions,
    rust_parsed: &ParseResult,
    rust_html: &str,
) {
    use markdev::ffi::{
        md_blocks, md_document_blocks, md_document_free, md_document_new, md_document_spans,
        md_free, md_html_bytes, md_html_free, md_html_render, md_parse, md_spans,
        HTMLRenderOptions, ParseOptions, DIALECT_MODE_EXPLICIT, FILE_ACCESS_NONE,
    };

    let parse_opts = ParseOptions {
        extensions: extensions.bits(),
        _reserved: 0,
    };
    unsafe {
        let handle = md_parse(
            fixture.markdown.as_ptr(),
            fixture.markdown.len(),
            &parse_opts,
        );
        assert!(
            !handle.is_null(),
            "{} ({mode_name}) md_parse returned null",
            fixture.id
        );
        let mut span_count = 0usize;
        let span_ptr = md_spans(handle, &mut span_count);
        assert_eq!(span_count, rust_parsed.spans.len());
        if span_count > 0 {
            let ffi_spans = std::slice::from_raw_parts(span_ptr, span_count);
            assert_eq!(count_spans(ffi_spans), count_spans(&rust_parsed.spans));
        }
        let mut block_count = 0usize;
        let block_ptr = md_blocks(handle, &mut block_count);
        assert_eq!(block_count, rust_parsed.blocks.len());
        if block_count > 0 {
            let ffi_blocks = std::slice::from_raw_parts(block_ptr, block_count);
            assert_eq!(count_blocks(ffi_blocks), count_blocks(&rust_parsed.blocks));
        }
        md_free(handle);

        let doc = md_document_new(
            fixture.markdown.as_ptr(),
            fixture.markdown.len(),
            &parse_opts,
            std::ptr::null_mut(),
        );
        assert!(!doc.is_null());
        let mut doc_spans = 0usize;
        md_document_spans(doc, &mut doc_spans);
        assert_eq!(doc_spans, rust_parsed.spans.len());
        let mut doc_blocks = 0usize;
        md_document_blocks(doc, &mut doc_blocks);
        assert_eq!(doc_blocks, rust_parsed.blocks.len());
        md_document_free(doc);

        let html_opts = HTMLRenderOptions {
            base: std::ptr::null(),
            base_len: 0,
            vault: std::ptr::null(),
            vault_len: 0,
            output: std::ptr::null(),
            output_len: 0,
            extensions: extensions.bits(),
            dialect_mode: DIALECT_MODE_EXPLICIT,
            file_access: FILE_ACCESS_NONE,
            file_urls: false,
            _reserved: 0,
        };
        let html_handle = md_html_render(
            fixture.markdown.as_ptr(),
            fixture.markdown.len(),
            fixture.id.as_ptr(),
            fixture.id.len(),
            &html_opts,
        );
        assert!(!html_handle.is_null());
        let mut html_len = 0usize;
        let html_ptr = md_html_bytes(html_handle, &mut html_len);
        let ffi_html = std::str::from_utf8(std::slice::from_raw_parts(html_ptr, html_len)).unwrap();
        assert_eq!(
            ffi_html, rust_html,
            "{} ({mode_name}) FFI HTML drifted from Rust HTML",
            fixture.id
        );
        md_html_free(html_handle);
    }
}

fn assert_parse_equal(expected: &ParseResult, actual: &ParseResult, id: &str, mode: &str) {
    assert_eq!(
        expected.spans.len(),
        actual.spans.len(),
        "{id} ({mode}) span count drift"
    );
    assert_eq!(
        expected.markers.len(),
        actual.markers.len(),
        "{id} ({mode}) marker count drift"
    );
    assert_eq!(
        expected.blocks.len(),
        actual.blocks.len(),
        "{id} ({mode}) block count drift"
    );
    assert_eq!(
        count_spans(&expected.spans),
        count_spans(&actual.spans),
        "{id} ({mode}) span kinds drift"
    );
    assert_eq!(
        count_blocks(&expected.blocks),
        count_blocks(&actual.blocks),
        "{id} ({mode}) block kinds drift"
    );
}

#[test]
fn shared_spec_corpus_passes_strict_gfm_and_obsidian_modes() {
    let fixtures = load_corpus();
    assert!(
        fixtures.len() >= 10,
        "expected comprehensive spec corpus, found only {} fixtures",
        fixtures.len()
    );
    let mut categories = BTreeMap::<String, usize>::new();
    for fixture in &fixtures {
        *categories.entry(fixture.category.clone()).or_insert(0) += 1;
        verify_fixture_mode(
            fixture,
            "strict_gfm",
            SyntaxExtensions::strict_gfm(),
            &fixture.strict_gfm,
        );
        verify_fixture_mode(
            fixture,
            "obsidian_vault",
            SyntaxExtensions::obsidian_vault(),
            &fixture.obsidian_vault,
        );
    }
    assert!(categories.contains_key("commonmark"));
    assert!(categories.contains_key("gfm"));
    assert!(categories.contains_key("obsidian_conflict"));
}
