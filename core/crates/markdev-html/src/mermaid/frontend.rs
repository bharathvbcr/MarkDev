//! Shared pure-Rust Mermaid preprocessor and line/comment frontend.
//!
//! All six diagram parsers consume lines produced by [`preprocess`]:
//! - Leading YAML frontmatter (`--- ... ---`) is stripped before header detection.
//! - Single-line and multiline `%%{init:...}%%` directive blocks are stripped
//!   cleanly (unclosed blocks still return a parse error).
//! - `%%` line comments are stripped outside quoted strings while preserving
//!   `%%` sequences inside `"..."` and `'...'` labels.
//! - `click` callback/link lines are stripped uniformly across all diagram kinds.

use super::MermaidError;

/// Result of preprocessing raw Mermaid source before diagram-specific parsing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PreprocessedSource {
    /// Non-empty, comment-stripped, trimmed logical lines (frontmatter and
    /// `%%{...}%%` directives removed).
    pub lines: Vec<String>,
}

/// Preprocesses raw Mermaid source: strips leading YAML frontmatter, removes
/// single-line and multiline `%%{...}%%` directive blocks, skips `click`
/// lines, and strips `%%` comments outside quoted strings.
pub fn preprocess(source: &str) -> Result<PreprocessedSource, MermaidError> {
    let without_frontmatter = strip_yaml_frontmatter(source);
    let without_directives = strip_directives(without_frontmatter)?;

    let mut lines = Vec::new();
    for raw_line in without_directives.lines() {
        let code = strip_comment_preserving_quotes(raw_line).trim();
        if code.is_empty() {
            continue;
        }
        let lower = code.to_ascii_lowercase();
        if lower == "click" || lower.starts_with("click ") || lower.starts_with("click\t") {
            continue;
        }
        lines.push(code.to_owned());
    }

    Ok(PreprocessedSource { lines })
}

/// Strips a leading YAML frontmatter block delimited by `---` lines if present.
///
/// If a leading `---` has no closing `---`, returns the input unchanged so the
/// parser reports a clear syntax/header error rather than silently emptying it.
pub fn strip_yaml_frontmatter(source: &str) -> &str {
    // Skip leading UTF-8 BOM and blank lines before checking for `---`.
    let trimmed_bom = source.strip_prefix('\u{feff}').unwrap_or(source);
    let mut offset = 0usize;
    let mut found_open = false;
    let mut after_open = 0usize;

    for line in trimmed_bom.split_inclusive('\n') {
        let content = line.trim();
        if !found_open {
            if content.is_empty() {
                offset += line.len();
                continue;
            }
            if content == "---" {
                found_open = true;
                offset += line.len();
                after_open = offset;
                continue;
            }
            return trimmed_bom;
        } else {
            offset += line.len();
            if content == "---" {
                return &trimmed_bom[offset..];
            }
        }
    }

    // Unclosed frontmatter: leave intact so header detection fails cleanly.
    let _ = after_open;
    trimmed_bom
}

/// Removes single-line and multiline `%%{...}%%` directive blocks outside
/// quoted strings. Unclosed `%%{...` blocks return [`MermaidError::Parse`].
fn strip_directives(input: &str) -> Result<String, MermaidError> {
    let mut out = String::with_capacity(input.len());
    let bytes = input.as_bytes();
    let mut i = 0usize;
    let mut in_double = false;
    let mut in_single = false;

    while i < bytes.len() {
        let b = bytes[i];
        if b == b'\n' {
            // Reset unclosed quote tracking at line boundaries so a stray
            // apostrophe in prose (e.g. `Don't`) never swallows later directives.
            in_double = false;
            in_single = false;
            out.push('\n');
            i += 1;
            continue;
        }
        if b == b'"' && !in_single {
            in_double = !in_double;
            out.push('"');
            i += 1;
            continue;
        }
        if b == b'\'' && !in_double {
            in_single = !in_single;
            out.push('\'');
            i += 1;
            continue;
        }

        if !in_double && !in_single && input[i..].starts_with("%%{") {
            let directive_start = i;
            let rest = &input[i + 3..];
            let Some(rel_end) = rest.find("}%%") else {
                return Err(MermaidError::Parse(
                    "unclosed `%%{...}%%` directive block".into(),
                ));
            };
            let directive_end = i + 3 + rel_end + 3;
            let directive_text = &input[directive_start..directive_end];
            // Preserve a newline if the directive spanned lines so adjacent
            // statements never fuse onto one line.
            if directive_text.contains('\n') {
                out.push('\n');
            }
            i = directive_end;
            continue;
        }

        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }

    Ok(out)
}

/// Strips a trailing `%% ...` comment from a single line while preserving any
/// `%%` occurring inside `"..."` or `'...'` quoted strings.
pub fn strip_comment_preserving_quotes(line: &str) -> &str {
    let bytes = line.as_bytes();
    let mut in_double = false;
    let mut in_single = false;
    let mut i = 0usize;

    while i < bytes.len() {
        match bytes[i] {
            b'"' if !in_single => {
                in_double = !in_double;
                i += 1;
            }
            b'\'' if !in_double => {
                in_single = !in_single;
                i += 1;
            }
            b'%' if !in_double && !in_single && bytes.get(i + 1) == Some(&b'%') => {
                return &line[..i];
            }
            _ => {
                i += 1;
            }
        }
    }
    line
}

/// Case-insensitive ASCII prefix strip.
pub fn strip_prefix_ci<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    // `get` answers None where the prefix's length is not a character
    // boundary of `s`; indexing there panics.
    let head = s.get(..prefix.len())?;
    head.eq_ignore_ascii_case(prefix)
        .then(|| &s[prefix.len()..])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips_yaml_frontmatter_before_header() {
        let src =
            "---\ntitle: Architecture\nconfig:\n  theme: neutral\n---\nflowchart TD\n  A --> B";
        let pre = preprocess(src).expect("should preprocess frontmatter");
        assert_eq!(pre.lines, vec!["flowchart TD", "A --> B"]);
    }

    #[test]
    fn strips_multiline_init_directives_including_remote_themes() {
        let safe = "%%{\n  init: {\n    'theme': 'base'\n  }\n}%%\nflowchart LR\n  A --> B";
        let pre = preprocess(safe).expect("safe multiline init should pass");
        assert_eq!(pre.lines, vec!["flowchart LR", "A --> B"]);

        let remote_multiline =
            "%%{\n  init: {\n    'themeURL': 'https://evil.example/a.css',\n    'icon': 'fa:fa-car'\n  }\n}%%\nflowchart LR\n  A --> B";
        let pre_remote = preprocess(remote_multiline).expect("remote init directive should strip");
        assert_eq!(pre_remote.lines, vec!["flowchart LR", "A --> B"]);

        let unclosed =
            "%%{init: {'themeURL': 'https://evil.example/a.css'}\nflowchart LR\n  A --> B";
        assert!(matches!(preprocess(unclosed), Err(MermaidError::Parse(_))));
    }

    #[test]
    fn preserves_percent_comment_tokens_inside_quoted_labels() {
        let src = "flowchart TD\n  A[\"100%% ready\"] --> B[\"50%% done\"] %% trailing comment";
        let pre = preprocess(src).expect("quoted %% should survive");
        assert_eq!(
            pre.lines,
            vec!["flowchart TD", "A[\"100%% ready\"] --> B[\"50%% done\"]"]
        );
    }

    #[test]
    fn strip_prefix_ci_never_slices_inside_a_character() {
        // `A[\u{1F600}\u{202E}]`: the prefix length of `section ` (8) lands inside U+202E.
        // Slicing there panicked, and through `md_mermaid_render` a panic
        // aborts the host app — a note could take MarkDev down.
        let line = "A[\u{1F600}\u{202E}]";
        for prefix in ["note ", "section ", "participant ", "a", "a[\u{1F600}"] {
            let _ = strip_prefix_ci(line, prefix);
        }
        assert_eq!(strip_prefix_ci("é note", "é "), Some("note"));
        assert_eq!(strip_prefix_ci("NOTE x", "note "), Some("x"));
        assert_eq!(strip_prefix_ci("no", "note "), None);
    }

    #[test]
    fn strips_click_directives_and_preserves_quoted_labels() {
        let src = "flowchart TD\n  A[\"click here\"] --> B[\"%%{init}%%\"]\n  click A \"https://example.com\"\n  CLICK B call fn()";
        let pre = preprocess(src).expect("click lines should be stripped cleanly");
        assert_eq!(
            pre.lines,
            vec!["flowchart TD", "A[\"click here\"] --> B[\"%%{init}%%\"]"]
        );
    }
}
