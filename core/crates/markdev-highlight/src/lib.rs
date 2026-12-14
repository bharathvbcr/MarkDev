//! Syntax highlighting for fenced code blocks.
//!
//! Real tree-sitter grammars rather than a regex tokenizer. Raw strings,
//! nested template literals, and regex-vs-division ambiguity are exactly the
//! cases a pattern-based highlighter gets wrong, and they show up constantly
//! in the code people paste into notes.
//!
//! Offsets are UTF-16 and relative to the code block's own text, matching the
//! rest of the FFI so Swift never converts anything.

use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::OnceLock;

use serde::{Deserialize, Serialize};
use tree_sitter_highlight::{HighlightConfiguration, HighlightEvent, Highlighter};

thread_local! {
    /// Reused per-thread tree-sitter highlighter so multi-block documents do
    /// not rebuild parser state on every fenced code block.
    static HIGHLIGHTER: RefCell<Highlighter> = RefCell::new(Highlighter::new());
}

#[cfg(feature = "fallback-syntect")]
mod fallback;

/// Maximum UTF-8 bytes admitted to one tree-sitter highlight pass.
pub const MAX_HIGHLIGHT_CODE_BYTES: usize = 1024 * 1024;
/// Maximum UTF-8 bytes in a language identifier before trimming/lowercasing.
pub const MAX_HIGHLIGHT_LANGUAGE_BYTES: usize = 64;
/// Maximum materialized highlight spans per code block.
pub const MAX_HIGHLIGHT_SPANS: usize = 250_000;
/// Maximum events consumed from tree-sitter for one code block.
pub const MAX_HIGHLIGHT_EVENTS: usize = 2_000_000;
/// Maximum nested highlight captures.
pub const MAX_HIGHLIGHT_NESTING: usize = 256;
const UTF16_CHECKPOINT_BYTES: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HighlightError {
    CodeTooLarge,
    LanguageTooLong,
    InteriorNul,
    TooManyEvents,
    TooDeep,
    TooManySpans,
    Grammar,
}

/// A highlighted token class.
///
/// Deliberately small: a palette with forty distinct colours is noise. These
/// are the distinctions a reader actually uses to scan code.
///
/// Discriminants are part of the FFI contract — append, never renumber.
#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum HighlightKind {
    Keyword = 0,
    String = 1,
    Number = 2,
    Comment = 3,
    Function = 4,
    Type = 5,
    Constant = 6,
    Variable = 7,
    Operator = 8,
    Punctuation = 9,
    Attribute = 10,
}

impl HighlightKind {
    /// CSS suffix used by HTML renderers (`hl-{name}`).
    pub const fn css_class(self) -> &'static str {
        match self {
            Self::Keyword => "keyword",
            Self::String => "string",
            Self::Number => "number",
            Self::Comment => "comment",
            Self::Function => "function",
            Self::Type => "type",
            Self::Constant => "constant",
            Self::Variable => "variable",
            Self::Operator => "operator",
            Self::Punctuation => "punctuation",
            Self::Attribute => "attribute",
        }
    }
}

/// A highlighted range within a code block, measured in UTF-8 bytes.
///
/// Used by Rust callers (such as `markdev-html`) that slice `&str` directly
/// without going through the UTF-16 FFI layout.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ByteSpan {
    /// UTF-8 byte start offset from the start of the code.
    pub start: usize,
    /// UTF-8 byte end offset (exclusive) from the start of the code.
    pub end: usize,
    pub kind: HighlightKind,
}

/// A highlighted range within a code block.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct HighlightSpan {
    /// UTF-16 offset from the start of the code, not the document.
    pub start: u32,
    pub end: u32,
    pub kind: u16,
    pub _padding: u16,
}

/// Capture names requested from each grammar, in priority order.
///
/// tree-sitter resolves a capture to the *first* matching entry, so more
/// specific names must come before their prefixes — `function.builtin` before
/// `function`, or every builtin would resolve as a plain function.
const CAPTURES: &[(&str, HighlightKind)] = &[
    ("attribute", HighlightKind::Attribute),
    ("boolean", HighlightKind::Constant),
    ("comment.documentation", HighlightKind::Comment),
    ("comment", HighlightKind::Comment),
    ("constant.builtin", HighlightKind::Constant),
    ("constant", HighlightKind::Constant),
    ("constructor", HighlightKind::Type),
    ("escape", HighlightKind::String),
    ("function.builtin", HighlightKind::Function),
    ("function.method", HighlightKind::Function),
    ("function", HighlightKind::Function),
    ("keyword", HighlightKind::Keyword),
    ("label", HighlightKind::Constant),
    ("number", HighlightKind::Number),
    ("operator", HighlightKind::Operator),
    ("property", HighlightKind::Variable),
    ("punctuation.bracket", HighlightKind::Punctuation),
    ("punctuation.delimiter", HighlightKind::Punctuation),
    ("punctuation.special", HighlightKind::Punctuation),
    ("string.escape", HighlightKind::String),
    ("string.special", HighlightKind::String),
    ("string", HighlightKind::String),
    ("tag", HighlightKind::Type),
    ("text.emphasis", HighlightKind::String),
    ("text.literal", HighlightKind::String),
    ("text.reference", HighlightKind::Type),
    ("text.strong", HighlightKind::Keyword),
    ("text.title", HighlightKind::Keyword),
    ("text.uri", HighlightKind::Attribute),
    ("type.builtin", HighlightKind::Type),
    ("type", HighlightKind::Type),
    ("variable.builtin", HighlightKind::Constant),
    ("variable.parameter", HighlightKind::Variable),
    ("variable", HighlightKind::Variable),
];

fn capture_names() -> Vec<String> {
    CAPTURES.iter().map(|(name, _)| name.to_string()).collect()
}

/// Builds the per-language configurations once.
///
/// Grammar loading parses a query file, which is slow enough that doing it
/// per code block would be visible while scrolling a document full of code.
fn configurations() -> &'static HashMap<&'static str, HighlightConfiguration> {
    static CONFIGS: OnceLock<HashMap<&'static str, HighlightConfiguration>> = OnceLock::new();
    CONFIGS.get_or_init(|| {
        let names = capture_names();
        let mut map = HashMap::new();

        let mut add = |keys: &[&'static str],
                       language: tree_sitter::Language,
                       highlights: &str,
                       injections: &str,
                       locals: &str| {
            // Configurations are neither cloneable nor shareable, so each
            // alias builds its own from a fresh clone of the language.
            for key in keys {
                let Ok(mut config) = HighlightConfiguration::new(
                    language.clone(),
                    *key,
                    highlights,
                    injections,
                    locals,
                ) else {
                    // A grammar that fails to configure simply offers no
                    // highlighting; the block still renders as plain text.
                    continue;
                };
                config.configure(&names);
                map.insert(*key, config);
            }
        };

        add(
            &["rust", "rs"],
            tree_sitter_rust::LANGUAGE.into(),
            tree_sitter_rust::HIGHLIGHTS_QUERY,
            tree_sitter_rust::INJECTIONS_QUERY,
            "",
        );
        add(
            &["swift"],
            tree_sitter_swift::LANGUAGE.into(),
            tree_sitter_swift::HIGHLIGHTS_QUERY,
            "",
            tree_sitter_swift::LOCALS_QUERY,
        );
        add(
            &["javascript", "js", "jsx", "mjs", "cjs"],
            tree_sitter_javascript::LANGUAGE.into(),
            tree_sitter_javascript::HIGHLIGHT_QUERY,
            tree_sitter_javascript::INJECTIONS_QUERY,
            tree_sitter_javascript::LOCALS_QUERY,
        );
        let ts_highlights = format!(
            "{}\n{}",
            tree_sitter_javascript::HIGHLIGHT_QUERY,
            tree_sitter_typescript::HIGHLIGHTS_QUERY
        );
        let ts_locals = format!(
            "{}\n{}",
            tree_sitter_javascript::LOCALS_QUERY,
            tree_sitter_typescript::LOCALS_QUERY
        );
        add(
            &["typescript", "ts", "mts", "cts"],
            tree_sitter_typescript::LANGUAGE_TYPESCRIPT.into(),
            &ts_highlights,
            "",
            &ts_locals,
        );
        let tsx_highlights = format!(
            "{}\n{}\n{}",
            tree_sitter_javascript::HIGHLIGHT_QUERY,
            tree_sitter_javascript::JSX_HIGHLIGHT_QUERY,
            tree_sitter_typescript::HIGHLIGHTS_QUERY
        );
        add(
            &["tsx"],
            tree_sitter_typescript::LANGUAGE_TSX.into(),
            &tsx_highlights,
            "",
            &ts_locals,
        );
        add(
            &["python", "py"],
            tree_sitter_python::LANGUAGE.into(),
            tree_sitter_python::HIGHLIGHTS_QUERY,
            "",
            "",
        );
        add(
            &["go", "golang"],
            tree_sitter_go::LANGUAGE.into(),
            tree_sitter_go::HIGHLIGHTS_QUERY,
            "",
            "",
        );
        add(
            &["json", "jsonc"],
            tree_sitter_json::LANGUAGE.into(),
            tree_sitter_json::HIGHLIGHTS_QUERY,
            "",
            "",
        );
        add(
            &["html", "htm"],
            tree_sitter_html::LANGUAGE.into(),
            tree_sitter_html::HIGHLIGHTS_QUERY,
            tree_sitter_html::INJECTIONS_QUERY,
            "",
        );
        add(
            &["css"],
            tree_sitter_css::LANGUAGE.into(),
            tree_sitter_css::HIGHLIGHTS_QUERY,
            "",
            "",
        );
        add(
            &["yaml", "yml"],
            tree_sitter_yaml::LANGUAGE.into(),
            tree_sitter_yaml::HIGHLIGHTS_QUERY,
            "",
            "",
        );
        add(
            &["bash", "sh", "shell", "zsh"],
            tree_sitter_bash::LANGUAGE.into(),
            tree_sitter_bash::HIGHLIGHT_QUERY,
            "",
            "",
        );
        add(
            &["toml"],
            tree_sitter_toml_ng::LANGUAGE.into(),
            tree_sitter_toml_ng::HIGHLIGHTS_QUERY,
            "",
            "",
        );
        let md_highlights = format!(
            "{}\n(html_block) @tag\n((html_block) @comment (#match? @comment \"^<!--\"))\n",
            tree_sitter_md::HIGHLIGHT_QUERY_BLOCK
        );
        add(
            &["markdown", "md"],
            tree_sitter_md::LANGUAGE.into(),
            &md_highlights,
            tree_sitter_md::INJECTION_QUERY_BLOCK,
            "",
        );

        map
    })
}

fn markdown_inline_configuration() -> Option<&'static HighlightConfiguration> {
    static INLINE: OnceLock<Option<HighlightConfiguration>> = OnceLock::new();
    INLINE
        .get_or_init(|| {
            let names = capture_names();
            let mut config = HighlightConfiguration::new(
                tree_sitter_md::INLINE_LANGUAGE.into(),
                "markdown_inline",
                tree_sitter_md::HIGHLIGHT_QUERY_INLINE,
                tree_sitter_md::INJECTION_QUERY_INLINE,
                "",
            )
            .ok()?;
            config.configure(&names);
            Some(config)
        })
        .as_ref()
}

/// Whether a language has a grammar available.
pub fn supports(language: &str) -> bool {
    supports_checked(language).unwrap_or(false)
}

/// Bounded language lookup used by untrusted-input boundaries.
pub fn supports_checked(language: &str) -> Result<bool, HighlightError> {
    let key = normalized_language(language)?;
    #[cfg(feature = "fallback-syntect")]
    {
        Ok(configurations().contains_key(key.as_str()) || fallback::supports(key.as_str()))
    }
    #[cfg(not(feature = "fallback-syntect"))]
    {
        Ok(configurations().contains_key(key.as_str()))
    }
}

/// Languages MarkDev can highlight, for diagnostics and tests.
pub fn languages() -> Vec<&'static str> {
    let mut names: Vec<&'static str> = configurations().keys().copied().collect();
    names.sort_unstable();
    names
}

/// Highlights `code`, returning UTF-8 byte ranges relative to it.
///
/// Returns empty for an unknown language or a grammar/limit error — code
/// without highlighting reads fine, so failing soft is right here.
pub fn highlight_bytes(language: &str, code: &str) -> Vec<ByteSpan> {
    highlight_bytes_checked(language, code).unwrap_or_default()
}

/// Highlights a bounded input, returning UTF-8 byte ranges and rejecting the
/// entire result on every limit or grammar error so a prefix can never
/// masquerade as complete highlighting.
pub fn highlight_bytes_checked(
    language: &str,
    code: &str,
) -> Result<Vec<ByteSpan>, HighlightError> {
    if code.len() > MAX_HIGHLIGHT_CODE_BYTES {
        return Err(HighlightError::CodeTooLarge);
    }
    let key = normalized_language(language)?;
    let Some(config) = configurations().get(key.as_str()) else {
        #[cfg(feature = "fallback-syntect")]
        {
            return fallback::highlight_bytes(key.as_str(), code);
        }
        #[cfg(not(feature = "fallback-syntect"))]
        return Ok(Vec::new());
    };

    HIGHLIGHTER.with(|cell| {
        if let Ok(mut cached) = cell.try_borrow_mut() {
            let result = highlight_with(&mut cached, config, code);
            if result.is_err() {
                *cached = Highlighter::new();
            }
            result
        } else {
            let mut fallback = Highlighter::new();
            highlight_with(&mut fallback, config, code)
        }
    })
}

fn highlight_with(
    highlighter: &mut Highlighter,
    config: &HighlightConfiguration,
    code: &str,
) -> Result<Vec<ByteSpan>, HighlightError> {
    // Only Markdown resolves injections: its fences name the language of the
    // code inside them, and its inline grammar is a second grammar of its own.
    // Rust, JavaScript and HTML carry injection queries too (macro bodies,
    // tagged templates, `<script>`/`<style>`), and resolving those would
    // change what every block in those languages draws.
    let resolves_injections = matches!(config.language_name.as_str(), "markdown" | "md");
    let events = highlighter
        .highlight(config, code.as_bytes(), None, |injection| {
            if !resolves_injections {
                None
            } else if injection == "markdown_inline" {
                markdown_inline_configuration()
            } else {
                configurations().get(injection)
            }
        })
        .map_err(|_| HighlightError::Grammar)?;

    let mut spans: Vec<ByteSpan> = Vec::new();
    // tree-sitter nests highlights; the innermost is the one that should win,
    // so the stack's top is applied to any source between events.
    let mut stack: Vec<HighlightKind> = Vec::new();
    let mut event_count = 0usize;

    for event in events {
        charge_event(&mut event_count)?;
        let event = event.map_err(|_| HighlightError::Grammar)?;
        match event {
            HighlightEvent::HighlightStart(highlight) => {
                if let Some((_, kind)) = CAPTURES.get(highlight.0) {
                    push_capture(&mut stack, *kind)?;
                }
            }
            HighlightEvent::HighlightEnd => {
                stack.pop();
            }
            HighlightEvent::Source { start, end } => {
                let Some(kind) = stack.last().copied() else {
                    continue;
                };
                if start >= end {
                    continue;
                }
                push_byte_span(&mut spans, ByteSpan { start, end, kind })?;
            }
        }
    }

    Ok(spans)
}

/// Highlights `code`, returning UTF-16 ranges relative to it.
///
/// Returns empty for an unknown language or a grammar error — code without
/// highlighting reads fine, so failing soft is right here.
pub fn highlight(language: &str, code: &str) -> Vec<HighlightSpan> {
    highlight_checked(language, code).unwrap_or_default()
}

/// Highlights a bounded input, rejecting the entire result on every limit or
/// grammar error so a prefix can never masquerade as complete highlighting.
pub fn highlight_checked(language: &str, code: &str) -> Result<Vec<HighlightSpan>, HighlightError> {
    let byte_spans = highlight_bytes_checked(language, code)?;
    if byte_spans.is_empty() {
        return Ok(Vec::new());
    }

    let mapper = ByteToUtf16::new(code);
    let mut spans: Vec<HighlightSpan> = Vec::with_capacity(byte_spans.len());
    for byte_span in byte_spans {
        let span = HighlightSpan {
            start: mapper.to_utf16(byte_span.start),
            end: mapper.to_utf16(byte_span.end),
            kind: byte_span.kind as u16,
            _padding: 0,
        };
        push_span(&mut spans, span)?;
    }

    Ok(spans)
}

fn push_byte_span(spans: &mut Vec<ByteSpan>, span: ByteSpan) -> Result<(), HighlightError> {
    if let Some(last) = spans.last_mut() {
        if last.kind == span.kind && last.end == span.start {
            last.end = span.end;
            return Ok(());
        }
    }
    if spans.len() >= MAX_HIGHLIGHT_SPANS {
        return Err(HighlightError::TooManySpans);
    }
    spans.push(span);
    Ok(())
}

fn charge_event(event_count: &mut usize) -> Result<(), HighlightError> {
    *event_count = event_count
        .checked_add(1)
        .ok_or(HighlightError::TooManyEvents)?;
    if *event_count > MAX_HIGHLIGHT_EVENTS {
        return Err(HighlightError::TooManyEvents);
    }
    Ok(())
}

fn push_capture(stack: &mut Vec<HighlightKind>, kind: HighlightKind) -> Result<(), HighlightError> {
    if stack.len() >= MAX_HIGHLIGHT_NESTING {
        return Err(HighlightError::TooDeep);
    }
    stack.push(kind);
    Ok(())
}

fn push_span(spans: &mut Vec<HighlightSpan>, span: HighlightSpan) -> Result<(), HighlightError> {
    // Adjacent runs of the same kind merge, which keeps the attribute count
    // down on long code blocks without weakening the materialized-span cap.
    if let Some(last) = spans.last_mut() {
        if last.kind == span.kind && last.end == span.start {
            last.end = span.end;
            return Ok(());
        }
    }
    if spans.len() >= MAX_HIGHLIGHT_SPANS {
        return Err(HighlightError::TooManySpans);
    }
    spans.push(span);
    Ok(())
}

fn normalized_language(language: &str) -> Result<String, HighlightError> {
    if language.len() > MAX_HIGHLIGHT_LANGUAGE_BYTES {
        return Err(HighlightError::LanguageTooLong);
    }
    if language.as_bytes().contains(&0) {
        return Err(HighlightError::InteriorNul);
    }
    Ok(language.trim().to_lowercase())
}

/// Byte to UTF-16 offset mapping, with an ASCII fast path.
struct ByteToUtf16<'a> {
    text: &'a str,
    checkpoints: Option<Vec<(u32, u32)>>,
    len: u32,
}

impl<'a> ByteToUtf16<'a> {
    fn new(text: &'a str) -> Self {
        if text.is_ascii() {
            return Self {
                text,
                checkpoints: None,
                len: text.len() as u32,
            };
        }
        let mut checkpoints = Vec::with_capacity(text.len() / UTF16_CHECKPOINT_BYTES + 2);
        let mut utf16 = 0u32;
        let mut last_checkpoint = 0usize;
        for (byte, ch) in text.char_indices() {
            if byte == 0 || byte.saturating_sub(last_checkpoint) >= UTF16_CHECKPOINT_BYTES {
                checkpoints.push((byte as u32, utf16));
                last_checkpoint = byte;
            }
            utf16 += ch.len_utf16() as u32;
        }
        if checkpoints.last().map(|&(byte, _)| byte as usize) != Some(text.len()) {
            checkpoints.push((text.len() as u32, utf16));
        }
        Self {
            text,
            checkpoints: Some(checkpoints),
            len: utf16,
        }
    }

    fn to_utf16(&self, byte: usize) -> u32 {
        let Some(checkpoints) = &self.checkpoints else {
            return (byte as u32).min(self.len);
        };
        let target = byte.min(self.text.len());
        let index = match checkpoints.binary_search_by_key(&(target as u32), |&(b, _)| b) {
            Ok(index) => return checkpoints[index].1,
            Err(0) => 0,
            Err(index) => index - 1,
        };
        let (start_byte, mut utf16) = checkpoints[index];
        for (relative, character) in self.text[start_byte as usize..].char_indices() {
            let character_start = start_byte as usize + relative;
            if character_start >= target
                || character_start.saturating_add(character.len_utf8()) > target
            {
                break;
            }
            utf16 += character.len_utf16() as u32;
        }
        utf16.min(self.len)
    }
}

#[cfg(test)]
mod limit_tests {
    use super::*;

    #[test]
    fn event_budget_accepts_exactly_the_limit_and_rejects_plus_one() {
        let mut count = 0;
        for _ in 0..MAX_HIGHLIGHT_EVENTS {
            charge_event(&mut count).expect("exact event budget");
        }
        assert_eq!(count, MAX_HIGHLIGHT_EVENTS);
        assert_eq!(charge_event(&mut count), Err(HighlightError::TooManyEvents));
    }

    #[test]
    fn capture_depth_accepts_exactly_the_limit_and_rejects_plus_one() {
        let mut stack = Vec::new();
        for _ in 0..MAX_HIGHLIGHT_NESTING {
            push_capture(&mut stack, HighlightKind::Keyword).expect("exact nesting budget");
        }
        assert_eq!(stack.len(), MAX_HIGHLIGHT_NESTING);
        assert_eq!(
            push_capture(&mut stack, HighlightKind::String),
            Err(HighlightError::TooDeep)
        );
    }

    #[test]
    fn span_budget_accepts_exactly_the_limit_and_rejects_plus_one() {
        let mut spans = Vec::new();
        for index in 0..MAX_HIGHLIGHT_SPANS {
            let start = u32::try_from(index * 2).expect("test offset");
            push_span(
                &mut spans,
                HighlightSpan {
                    start,
                    end: start + 1,
                    kind: HighlightKind::Keyword as u16,
                    _padding: 0,
                },
            )
            .expect("exact span budget");
        }
        assert_eq!(spans.len(), MAX_HIGHLIGHT_SPANS);
        assert_eq!(
            push_span(
                &mut spans,
                HighlightSpan {
                    start: 1_000_000,
                    end: 1_000_001,
                    kind: HighlightKind::String as u16,
                    _padding: 0,
                }
            ),
            Err(HighlightError::TooManySpans)
        );
    }

    #[test]
    fn byte_mapping_is_sparse_and_preserves_utf16_boundaries() {
        let text = "𝄞é".repeat(100_000);
        let mapper = ByteToUtf16::new(&text);
        let checkpoints = mapper.checkpoints.as_ref().expect("non-ASCII table");
        assert!(checkpoints.len() <= text.len() / UTF16_CHECKPOINT_BYTES + 2);
        for byte in [0, 1, 63, 64, 65, text.len() / 2, text.len()] {
            let target = byte.min(text.len());
            if text.is_char_boundary(target) {
                let expected = text[..target].chars().map(char::len_utf16).sum::<usize>() as u32;
                assert_eq!(mapper.to_utf16(byte), expected);
            } else {
                let previous = (0..target)
                    .rev()
                    .find(|candidate| text.is_char_boundary(*candidate))
                    .unwrap_or(0);
                let expected = text[..previous].chars().map(char::len_utf16).sum::<usize>() as u32;
                assert_eq!(mapper.to_utf16(byte), expected);
            }
        }
    }

    #[test]
    fn reentrant_call_falls_back_to_temporary_highlighter() {
        let code = "fn main() { let x = \"hello\"; }\n";
        let expected = highlight_bytes_checked("rust", code).expect("baseline highlight");

        let reentrant = HIGHLIGHTER.with(|cell| {
            let _active_borrow = cell.borrow_mut();
            highlight_bytes_checked("rust", code).expect("reentrant fallback highlight")
        });

        assert_eq!(reentrant, expected);

        let after = highlight_bytes_checked("rust", code).expect("post-reentrancy highlight");
        assert_eq!(after, expected);
    }

    #[test]
    fn cached_highlighter_recovers_after_span_limit_error() {
        let rust_code = "fn main() { let answer = 42; }\n";
        let expected_rust = highlight_bytes_checked("rust", rust_code).expect("baseline rust");

        // Each `1` in JSON is a distinct Number span separated by unhighlighted `,`,
        // exceeding MAX_HIGHLIGHT_SPANS (250_000) while staying under MAX_HIGHLIGHT_CODE_BYTES.
        let mut oversized_json = String::with_capacity(520_000);
        oversized_json.push('[');
        for _ in 0..255_000 {
            oversized_json.push_str("1,");
        }
        oversized_json.push_str("1]");
        assert!(oversized_json.len() <= MAX_HIGHLIGHT_CODE_BYTES);

        assert_eq!(
            highlight_bytes_checked("json", &oversized_json),
            Err(HighlightError::TooManySpans)
        );

        let recovered_rust =
            highlight_bytes_checked("rust", rust_code).expect("recovered rust highlight");
        assert_eq!(recovered_rust, expected_rust);
    }
}

#[cfg(test)]
mod injection_tests {
    use super::*;

    /// The same grammar configured with no injection query at all, so no
    /// injection callback can ever be consulted for it.
    fn without_injections(
        language: tree_sitter::Language,
        highlights: &str,
        locals: &str,
    ) -> HighlightConfiguration {
        let mut config = HighlightConfiguration::new(language, "reference", highlights, "", locals)
            .expect("reference grammar configures");
        config.configure(&capture_names());
        config
    }

    /// Injections are resolved for Markdown, whose fences name a language, and
    /// for nothing else. Rust, JavaScript and HTML ship injection queries of
    /// their own — macro bodies, tagged templates, `<script>` and `<style>` —
    /// and resolving them changes what every code block in those languages
    /// draws, which is not what adding a Markdown grammar asked for.
    #[test]
    fn only_markdown_resolves_injections() {
        let cases = [
            (
                "rust",
                without_injections(
                    tree_sitter_rust::LANGUAGE.into(),
                    tree_sitter_rust::HIGHLIGHTS_QUERY,
                    "",
                ),
                "fn main() { println!(\"{}\", value); let v = vec![1, 2, 3]; }\n",
            ),
            (
                "javascript",
                without_injections(
                    tree_sitter_javascript::LANGUAGE.into(),
                    tree_sitter_javascript::HIGHLIGHT_QUERY,
                    tree_sitter_javascript::LOCALS_QUERY,
                ),
                "const style = css`a { color: red; }`;\nconst page = html`<p>${x}</p>`;\n",
            ),
            (
                "html",
                without_injections(
                    tree_sitter_html::LANGUAGE.into(),
                    tree_sitter_html::HIGHLIGHTS_QUERY,
                    "",
                ),
                "<script>const x = 1; function f() { return x; }</script>\n<style>a { color: red; }</style>\n",
            ),
        ];
        for (language, reference, code) in cases {
            let expected = highlight_with(&mut Highlighter::new(), &reference, code)
                .expect("reference highlight");
            let actual = highlight_bytes_checked(language, code).expect("highlight");
            assert_eq!(actual, expected, "{language} output changed by injections");
        }

        // Markdown still resolves its own: a fenced block is highlighted in
        // the fence's language.
        let md = "# Title\n\n```rust\nfn main() {}\n```\n";
        let spans = highlight_bytes_checked("markdown", md).expect("markdown highlight");
        let fn_at = md.find("fn main").expect("fixture");
        assert!(
            spans
                .iter()
                .any(|s| s.start <= fn_at && fn_at + 2 <= s.end && s.kind == HighlightKind::Keyword),
            "{spans:?}"
        );
    }
}
