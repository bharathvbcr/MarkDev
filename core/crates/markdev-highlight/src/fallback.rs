//! Optional pure-Rust `syntect` fallback highlighter for languages without a
//! compiled tree-sitter grammar.
//!
//! Enabled via the `fallback-syntect` Cargo feature. Maps TextMate scopes onto
//! [`HighlightKind`] while preserving the exact FFI discriminants and span caps.

use std::sync::OnceLock;

use syntect::parsing::{ParseState, Scope, ScopeStack, SyntaxReference, SyntaxSet};
use syntect::util::LinesWithEndings;

use crate::{push_byte_span, ByteSpan, HighlightError, HighlightKind};

/// Lines longer than this are skipped by the regex-based `syntect` fallback to
/// keep worst-case line parsing bounded on minified files.
const MAX_SYNTECT_LINE_BYTES: usize = 16 * 1024;

fn syntax_set() -> &'static SyntaxSet {
    static SYNTAX_SET: OnceLock<SyntaxSet> = OnceLock::new();
    SYNTAX_SET.get_or_init(SyntaxSet::load_defaults_newlines)
}

fn find_syntect_syntax<'a>(ss: &'a SyntaxSet, key: &str) -> Option<&'a SyntaxReference> {
    if key.is_empty() || matches!(key, "plaintext" | "text" | "txt") {
        return None;
    }
    if let Some(syntax) = ss.find_syntax_by_token(key) {
        if syntax.name != "Plain Text" {
            return Some(syntax);
        }
    }

    let aliases: &[&str] = match key {
        "powershell" | "ps1" | "pwsh" | "psm1" => &["powershell", "ps1", "sh", "bat"],
        "kt" | "kts" | "kotlin" => &["kotlin", "kt", "java", "scala"],
        "nix" => &["nix", "hs", "sh"],
        "scheme" | "scm" | "rkt" | "racket" | "elisp" | "clojure" | "clj" => &["scheme", "lisp"],
        "svelte" => &["html"],
        "toml" | "ini" | "conf" | "env" | "properties" => &["toml", "ini", "yaml"],
        "dockerfile" | "containerfile" => &["dockerfile", "sh"],
        "makefile" | "justfile" | "mk" => &["Makefile", "sh"],
        "cpp" | "cxx" | "cc" | "hpp" | "hxx" | "c++" => &["cpp", "c"],
        "csharp" | "c#" | "cs" => &["cs"],
        "scss" | "sass" | "less" => &["scss", "css"],
        "mdx" => &["md"],
        "svg" | "xhtml" | "plist" => &["xml"],
        "hcl" | "tf" | "tfvars" => &["hcl", "yaml"],
        "fish" | "ksh" => &["sh"],
        "postgres" | "postgresql" | "sqlite" | "mysql" | "plsql" => &["sql"],
        _ => &[],
    };

    for candidate in aliases {
        if let Some(syntax) = ss
            .find_syntax_by_token(candidate)
            .or_else(|| ss.find_syntax_by_name(candidate))
        {
            if syntax.name != "Plain Text" {
                return Some(syntax);
            }
        }
    }

    None
}

pub(crate) fn supports(key: &str) -> bool {
    find_syntect_syntax(syntax_set(), key).is_some()
}

struct ScopeMatcher {
    comment: Scope,
    escape: Scope,
    string: Scope,
    numeric: Scope,
    constant: Scope,
    operator: Scope,
    keyword: Scope,
    storage: Scope,
    entity_func: Scope,
    support_func: Scope,
    var_func: Scope,
    entity_type: Scope,
    entity_class: Scope,
    entity_struct: Scope,
    entity_enum: Scope,
    entity_interface: Scope,
    entity_tag: Scope,
    support_type: Scope,
    support_class: Scope,
    inherited_class: Scope,
    attribute: Scope,
    annotation: Scope,
    decorator: Scope,
    preprocessor: Scope,
    property_name: Scope,
    entity_section: Scope,
    punctuation: Scope,
    variable: Scope,
    markup_heading: Scope,
    markup_raw: Scope,
    markup_link: Scope,
    markup_bold: Scope,
    markup_italic: Scope,
}

fn scope_matcher() -> &'static ScopeMatcher {
    static MATCHER: OnceLock<ScopeMatcher> = OnceLock::new();
    MATCHER.get_or_init(|| {
        let s = |name: &str| Scope::new(name).expect("static valid syntect scope");
        ScopeMatcher {
            comment: s("comment"),
            escape: s("constant.character.escape"),
            string: s("string"),
            numeric: s("constant.numeric"),
            constant: s("constant"),
            operator: s("keyword.operator"),
            keyword: s("keyword"),
            storage: s("storage"),
            entity_func: s("entity.name.function"),
            support_func: s("support.function"),
            var_func: s("variable.function"),
            entity_type: s("entity.name.type"),
            entity_class: s("entity.name.class"),
            entity_struct: s("entity.name.struct"),
            entity_enum: s("entity.name.enum"),
            entity_interface: s("entity.name.interface"),
            entity_tag: s("entity.name.tag"),
            support_type: s("support.type"),
            support_class: s("support.class"),
            inherited_class: s("entity.other.inherited-class"),
            attribute: s("entity.other.attribute-name"),
            annotation: s("meta.annotation"),
            decorator: s("meta.decorator"),
            preprocessor: s("meta.preprocessor"),
            property_name: s("support.type.property-name"),
            entity_section: s("entity.name.section"),
            punctuation: s("punctuation"),
            variable: s("variable"),
            markup_heading: s("markup.heading"),
            markup_raw: s("markup.raw"),
            markup_link: s("markup.underline.link"),
            markup_bold: s("markup.bold"),
            markup_italic: s("markup.italic"),
        }
    })
}

fn kind_from_scope_stack(stack: &[Scope]) -> Option<HighlightKind> {
    let m = scope_matcher();
    // Walk innermost-to-outermost so nested interpolations/types win over an
    // enclosing string or block scope.
    for &scope in stack.iter().rev() {
        if m.comment.is_prefix_of(scope) {
            return Some(HighlightKind::Comment);
        }
        if m.escape.is_prefix_of(scope) || m.string.is_prefix_of(scope) {
            return Some(HighlightKind::String);
        }
        if m.numeric.is_prefix_of(scope) {
            return Some(HighlightKind::Number);
        }
        if m.operator.is_prefix_of(scope) {
            return Some(HighlightKind::Operator);
        }
        if m.keyword.is_prefix_of(scope) || m.storage.is_prefix_of(scope) {
            return Some(HighlightKind::Keyword);
        }
        if m.entity_func.is_prefix_of(scope)
            || m.support_func.is_prefix_of(scope)
            || m.var_func.is_prefix_of(scope)
        {
            return Some(HighlightKind::Function);
        }
        if m.property_name.is_prefix_of(scope) || m.entity_section.is_prefix_of(scope) {
            return Some(HighlightKind::Attribute);
        }
        if m.entity_type.is_prefix_of(scope)
            || m.entity_class.is_prefix_of(scope)
            || m.entity_struct.is_prefix_of(scope)
            || m.entity_enum.is_prefix_of(scope)
            || m.entity_interface.is_prefix_of(scope)
            || m.entity_tag.is_prefix_of(scope)
            || m.support_type.is_prefix_of(scope)
            || m.support_class.is_prefix_of(scope)
            || m.inherited_class.is_prefix_of(scope)
        {
            return Some(HighlightKind::Type);
        }
        if m.attribute.is_prefix_of(scope)
            || m.annotation.is_prefix_of(scope)
            || m.decorator.is_prefix_of(scope)
            || m.preprocessor.is_prefix_of(scope)
        {
            return Some(HighlightKind::Attribute);
        }
        if m.constant.is_prefix_of(scope) {
            return Some(HighlightKind::Constant);
        }
        if m.variable.is_prefix_of(scope) {
            return Some(HighlightKind::Variable);
        }
        if m.punctuation.is_prefix_of(scope) {
            return Some(HighlightKind::Punctuation);
        }
        if m.markup_heading.is_prefix_of(scope) || m.markup_bold.is_prefix_of(scope) {
            return Some(HighlightKind::Keyword);
        }
        if m.markup_raw.is_prefix_of(scope) || m.markup_italic.is_prefix_of(scope) {
            return Some(HighlightKind::String);
        }
        if m.markup_link.is_prefix_of(scope) {
            return Some(HighlightKind::Attribute);
        }
    }
    None
}

pub(crate) fn highlight_bytes(key: &str, code: &str) -> Result<Vec<ByteSpan>, HighlightError> {
    let ss = syntax_set();
    let Some(syntax) = find_syntect_syntax(ss, key) else {
        return Ok(Vec::new());
    };

    let mut parse_state = ParseState::new(syntax);
    let mut scope_stack = ScopeStack::new();
    let mut spans: Vec<ByteSpan> = Vec::new();
    let mut line_offset = 0usize;

    for line in LinesWithEndings::from(code) {
        let line_len = line.len();
        if line_len <= MAX_SYNTECT_LINE_BYTES {
            let ops = parse_state
                .parse_line(line, ss)
                .map_err(|_| HighlightError::Grammar)?;

            let mut pos = 0usize;
            for (end, op) in ops.into_iter().chain(std::iter::once((
                line_len,
                syntect::parsing::ScopeStackOp::Noop,
            ))) {
                let clamped_end = end.min(line_len);
                if clamped_end > pos {
                    if let Some(kind) = kind_from_scope_stack(scope_stack.as_slice()) {
                        let visible_end = trim_line_ending(line, pos, clamped_end);
                        if visible_end > pos {
                            push_byte_span(
                                &mut spans,
                                ByteSpan {
                                    start: line_offset + pos,
                                    end: line_offset + visible_end,
                                    kind,
                                },
                            )?;
                        }
                    }
                    pos = clamped_end;
                }
                let _ = scope_stack.apply(&op);
            }
        }
        line_offset += line_len;
    }

    Ok(spans)
}

fn trim_line_ending(line: &str, start: usize, mut end: usize) -> usize {
    let bytes = line.as_bytes();
    while end > start && matches!(bytes[end - 1], b'\n' | b'\r') {
        end -= 1;
    }
    end
}
