//! Zero-dependency GFM 0.29 §6.9 extended autolink scanner.
//!
//! Shared by `markdev-md` (native editor `SpanKind::Link` spans) and
//! `markdev-html` (sanitized `<a href="...">` export) so both engines recognize
//! identical bare `www.`, `http://`, `https://`, and email autolinks without
//! mutating input source bytes.

use std::ops::Range;

/// Classification of a matched GFM §6.9 extended autolink.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AutolinkKind {
    /// Bare `www.<domain>...` autolink (synthesizes `http://` scheme).
    Www,
    /// Bare `http://` or `https://` URL autolink.
    Url,
    /// Bare `local@domain` email autolink (synthesizes `mailto:` scheme).
    Email,
}

/// A GFM §6.9 extended autolink found within a plain text slice.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutolinkMatch {
    /// Byte range within the scanned `text` slice.
    pub range: Range<usize>,
    /// Synthesized destination URL (`http://...`, `https://...`, or `mailto:...`).
    pub url: String,
    /// Which GFM §6.9 autolink rule matched.
    pub kind: AutolinkKind,
}

/// Scans `text` for non-overlapping GFM 0.29 §6.9 extended autolinks in
/// left-to-right order.
///
/// Recognizes:
/// - `www.` domains (prepending `http://`)
/// - `http://` and `https://` URLs
/// - email addresses (prepending `mailto:`)
///
/// Applies GFM §6.9 preceding-delimiter rules, domain validation (at least one
/// period and no underscores in the last two segments), `<` termination,
/// trailing punctuation stripping (`?`, `!`, `.`, `,`, `:`, `*`, `_`, `~`),
/// balanced trailing parentheses, and trailing entity-reference exclusion
/// (`&[A-Za-z0-9]+;`).
pub fn scan_gfm_autolinks(text: &str) -> Vec<AutolinkMatch> {
    // Fast path: skip text runs that cannot possibly contain any GFM autolink.
    if !text.contains('@') && !text.contains("://") && !text.contains("www.") {
        return Vec::new();
    }

    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut out = Vec::new();
    let mut cursor = 0usize;

    while cursor < len {
        // Find the earliest candidate trigger at or after `cursor`.
        if let Some(m) = try_match_url_or_www(text, cursor) {
            let next = m.range.end;
            out.push(m);
            cursor = next;
            continue;
        }

        if bytes[cursor] == b'@' {
            let min_start = out.last().map_or(0, |prev: &AutolinkMatch| prev.range.end);
            if let Some(m) = try_match_email(text, cursor, min_start) {
                let next = m.range.end;
                out.push(m);
                cursor = next;
                continue;
            }
        }

        let ch = text[cursor..].chars().next().unwrap();
        cursor += ch.len_utf8();
    }

    out
}

/// Returns `true` if `pos` is a valid start boundary for a `www.` or URL
/// autolink per GFM §6.9: start of text, after whitespace, or after `*`, `_`,
/// `~`, or `(`.
fn is_valid_url_boundary(text: &str, pos: usize) -> bool {
    if pos == 0 {
        return true;
    }
    match text[..pos].chars().next_back() {
        None => true,
        Some(ch) => ch.is_whitespace() || matches!(ch, '*' | '_' | '~' | '('),
    }
}

/// Attempts to match a `www.`, `http://`, or `https://` autolink starting at
/// byte offset `start`.
fn try_match_url_or_www(text: &str, start: usize) -> Option<AutolinkMatch> {
    let rest = &text[start..];
    let (prefix_len, kind) = if rest.starts_with("www.") {
        (4usize, AutolinkKind::Www)
    } else if rest.starts_with("http://") {
        (7usize, AutolinkKind::Url)
    } else if rest.starts_with("https://") {
        (8usize, AutolinkKind::Url)
    } else {
        return None;
    };

    if !is_valid_url_boundary(text, start) {
        return None;
    }

    // Consume zero or more non-whitespace, non-'<' characters.
    let mut end = start + prefix_len;
    for (rel, ch) in text[start + prefix_len..].char_indices() {
        if ch.is_whitespace() || ch == '<' {
            end = start + prefix_len + rel;
            break;
        }
        end = start + prefix_len + rel + ch.len_utf8();
    }

    if end <= start + prefix_len {
        return None;
    }

    // Apply GFM §6.9 extended autolink path validation until stable.
    let trimmed_end = trim_autolink_end(text, start, end);
    if trimmed_end <= start + prefix_len {
        return None;
    }

    // Extract the domain immediately following `www.` or `http(s)://`.
    let after_prefix = &text[start + prefix_len..trimmed_end];
    let domain_len = scan_domain_prefix(after_prefix);
    let domain = &after_prefix[..domain_len];
    if !is_valid_domain(domain) {
        return None;
    }

    let matched = &text[start..trimmed_end];
    let url = match kind {
        AutolinkKind::Www => format!("http://{matched}"),
        AutolinkKind::Url => matched.to_owned(),
        AutolinkKind::Email => unreachable!(),
    };

    Some(AutolinkMatch {
        range: start..trimmed_end,
        url,
        kind,
    })
}

/// Trims trailing punctuation, unmatched closing parentheses, and trailing
/// entity-reference-like `&[A-Za-z0-9]+;` sequences per GFM §6.9.
fn trim_autolink_end(text: &str, start: usize, mut end: usize) -> usize {
    loop {
        let prev_end = end;
        let cand = &text[start..end];

        // 1. Trailing punctuation: ?, !, ., ,, :, *, _, ~
        while let Some(ch) = text[start..end].chars().next_back() {
            if matches!(ch, '?' | '!' | '.' | ',' | ':' | '*' | '_' | '~') {
                end -= ch.len_utf8();
            } else {
                break;
            }
        }

        // 2. Unmatched trailing closing parentheses ')'
        if text[start..end].ends_with(')') {
            let mut open = 0usize;
            let mut close = 0usize;
            for ch in text[start..end].chars() {
                if ch == '(' {
                    open += 1;
                } else if ch == ')' {
                    close += 1;
                }
            }
            if close > open {
                let mut excess = close - open;
                while excess > 0 && text[start..end].ends_with(')') {
                    end -= 1;
                    excess -= 1;
                }
            }
        }

        // 3. Trailing entity reference `&[A-Za-z0-9]+;`
        let cur = &text[start..end];
        if cur.ends_with(';') {
            let bytes = cur.as_bytes();
            let mut j = bytes.len() - 1;
            while j > 0 && bytes[j - 1].is_ascii_alphanumeric() {
                j -= 1;
            }
            // Require at least one alphanumeric between `&` and `;`.
            if j < bytes.len() - 1 && j > 0 && bytes[j - 1] == b'&' {
                end = start + j - 1;
            }
        }

        if end == prev_end || cand.is_empty() {
            break;
        }
    }
    end
}

/// Returns the byte length of the maximal prefix of `s` consisting of domain
/// characters (alphanumeric, `_`, `-`, `.`).
fn scan_domain_prefix(s: &str) -> usize {
    let mut len = 0usize;
    for (idx, ch) in s.char_indices() {
        if ch.is_alphanumeric() || matches!(ch, '_' | '-' | '.') {
            len = idx + ch.len_utf8();
        } else {
            break;
        }
    }
    len
}

/// Validates a GFM §6.9 domain:
/// - Segments of alphanumeric, `_`, and `-` separated by `.`.
/// - At least one `.` (so at least two non-empty segments).
/// - No empty segments (no leading `.`, trailing `.`, or `..`).
/// - No `_` in the last two segments.
fn is_valid_domain(domain: &str) -> bool {
    if domain.is_empty() || domain.starts_with('.') || domain.ends_with('.') {
        return false;
    }
    let mut segments = Vec::new();
    for seg in domain.split('.') {
        if seg.is_empty() {
            return false;
        }
        segments.push(seg);
    }
    if segments.len() < 2 {
        return false;
    }
    let last_two = &segments[segments.len() - 2..];
    !last_two.iter().any(|seg| seg.contains('_'))
}

/// Attempts to match a GFM §6.9 extended email autolink centered at the `@`
/// byte offset `at_pos`, without overlapping before `min_start`.
fn try_match_email(text: &str, at_pos: usize, min_start: usize) -> Option<AutolinkMatch> {
    let bytes = text.as_bytes();

    // Scan local part backwards over `[A-Za-z0-9._+-]`.
    let mut start = at_pos;
    while start > min_start && is_email_local_byte(bytes[start - 1]) {
        start -= 1;
    }
    if start == at_pos {
        return None;
    }
    // If the byte immediately before `start` was an email local byte that was
    // blocked by `min_start`, this is not a standalone email.
    if start > 0 && start == min_start && is_email_local_byte(bytes[start - 1]) {
        return None;
    }

    // Scan domain forwards over `[A-Za-z0-9._-]`.
    let domain_start = at_pos + 1;
    let mut end = domain_start;
    while end < bytes.len() && is_email_domain_byte(bytes[end]) {
        end += 1;
    }
    if end == domain_start {
        return None;
    }

    // `+` cannot occur in the domain (`hello@mail+xyz.example` is invalid).
    if end < bytes.len() && bytes[end] == b'+' {
        return None;
    }

    // Trailing `.` is excluded from the email address (not invalidating it).
    while end > domain_start && bytes[end - 1] == b'.' {
        end -= 1;
    }
    if end == domain_start {
        return None;
    }

    // Last character of the domain must not be `-` or `_`.
    if matches!(bytes[end - 1], b'-' | b'_') {
        return None;
    }

    let domain = &text[domain_start..end];
    // Domain must contain at least one `.` and no empty segments.
    if !domain.contains('.') || domain.starts_with('.') || domain.contains("..") {
        return None;
    }

    let matched = &text[start..end];
    Some(AutolinkMatch {
        range: start..end,
        url: format!("mailto:{matched}"),
        kind: AutolinkKind::Email,
    })
}

#[inline]
fn is_email_local_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_' | b'+')
}

#[inline]
fn is_email_domain_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_')
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(text: &str) -> Vec<(&str, String, AutolinkKind)> {
        scan_gfm_autolinks(text)
            .into_iter()
            .map(|m| (&text[m.range], m.url, m.kind))
            .collect()
    }

    #[test]
    fn www_autolinks_prepend_http_and_trim_punctuation() {
        assert_eq!(
            found("www.commonmark.org"),
            vec![(
                "www.commonmark.org",
                "http://www.commonmark.org".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("Visit www.commonmark.org/help for more information."),
            vec![(
                "www.commonmark.org/help",
                "http://www.commonmark.org/help".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("Visit www.commonmark.org."),
            vec![(
                "www.commonmark.org",
                "http://www.commonmark.org".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("Visit www.commonmark.org/a.b."),
            vec![(
                "www.commonmark.org/a.b",
                "http://www.commonmark.org/a.b".to_owned(),
                AutolinkKind::Www
            )]
        );
    }

    #[test]
    fn balanced_parentheses_and_entities_and_lt() {
        assert_eq!(
            found("www.google.com/search?q=Markup+(business)"),
            vec![(
                "www.google.com/search?q=Markup+(business)",
                "http://www.google.com/search?q=Markup+(business)".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("www.google.com/search?q=Markup+(business)))"),
            vec![(
                "www.google.com/search?q=Markup+(business)",
                "http://www.google.com/search?q=Markup+(business)".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("(www.google.com/search?q=Markup+(business))"),
            vec![(
                "www.google.com/search?q=Markup+(business)",
                "http://www.google.com/search?q=Markup+(business)".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("www.google.com/search?q=(business))+ok"),
            vec![(
                "www.google.com/search?q=(business))+ok",
                "http://www.google.com/search?q=(business))+ok".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("www.google.com/search?q=commonmark&hl=en"),
            vec![(
                "www.google.com/search?q=commonmark&hl=en",
                "http://www.google.com/search?q=commonmark&hl=en".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("www.google.com/search?q=commonmark&hl;"),
            vec![(
                "www.google.com/search?q=commonmark",
                "http://www.google.com/search?q=commonmark".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert_eq!(
            found("www.commonmark.org/he<lp"),
            vec![(
                "www.commonmark.org/he",
                "http://www.commonmark.org/he".to_owned(),
                AutolinkKind::Www
            )]
        );
    }

    #[test]
    fn http_https_and_no_ftp() {
        assert_eq!(
            found("http://commonmark.org"),
            vec![(
                "http://commonmark.org",
                "http://commonmark.org".to_owned(),
                AutolinkKind::Url
            )]
        );
        assert_eq!(
            found("(Visit https://encrypted.google.com/search?q=Markup+(business))"),
            vec![(
                "https://encrypted.google.com/search?q=Markup+(business)",
                "https://encrypted.google.com/search?q=Markup+(business)".to_owned(),
                AutolinkKind::Url
            )]
        );
        assert!(found("Anonymous FTP is available at ftp://foo.bar.baz.").is_empty());
    }

    #[test]
    fn email_autolinks_follow_gfm_6_9_rules() {
        assert_eq!(
            found("foo@bar.baz"),
            vec![(
                "foo@bar.baz",
                "mailto:foo@bar.baz".to_owned(),
                AutolinkKind::Email
            )]
        );
        assert_eq!(
            found("hello@mail+xyz.example isn't valid, but hello+xyz@mail.example is."),
            vec![(
                "hello+xyz@mail.example",
                "mailto:hello+xyz@mail.example".to_owned(),
                AutolinkKind::Email
            )]
        );
        assert_eq!(
            found("a.b-c_d@a.b"),
            vec![(
                "a.b-c_d@a.b",
                "mailto:a.b-c_d@a.b".to_owned(),
                AutolinkKind::Email
            )]
        );
        assert_eq!(
            found("a.b-c_d@a.b."),
            vec![(
                "a.b-c_d@a.b",
                "mailto:a.b-c_d@a.b".to_owned(),
                AutolinkKind::Email
            )]
        );
        assert!(found("a.b-c_d@a.b-").is_empty());
        assert!(found("a.b-c_d@a.b_").is_empty());
    }

    #[test]
    fn domain_underscore_and_boundary_rules() {
        assert!(found("www.a_b.com").is_empty());
        assert_eq!(
            found("www.a_b.c.com"),
            vec![(
                "www.a_b.c.com",
                "http://www.a_b.c.com".to_owned(),
                AutolinkKind::Www
            )]
        );
        assert!(found("foohttps://example.com").is_empty());
        assert!(found("foowww.example.com").is_empty());
        assert_eq!(
            found("~https://example.com~"),
            vec![(
                "https://example.com",
                "https://example.com".to_owned(),
                AutolinkKind::Url
            )]
        );
    }

    #[test]
    fn multibyte_utf8_offsets_stay_on_char_boundaries() {
        let s = "日本語 https://example.com/café😀 — 連絡先 team@example.org。";
        let matches = scan_gfm_autolinks(s);
        assert_eq!(matches.len(), 2);
        assert_eq!(&s[matches[0].range.clone()], "https://example.com/café😀");
        assert_eq!(&s[matches[1].range.clone()], "team@example.org");
    }
}
