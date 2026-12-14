//! Bounded, symlink-safe `.markdevignore` rule engine shared by the Rust
//! vault scanner and C FFI callers, which also reads `.gitignore` and
//! `.git/info/exclude` when [`IgnoreOptions::honor_git_ignore`] opts in.
//!
//! No regex engine is used: glob matching runs with bounded iterative / DP
//! matching so hostile patterns cannot trigger catastrophic backtracking, and
//! both file size and rule counts are hard-capped.

use std::collections::HashMap;
use std::io::Read;
use std::path::{Component, Path, PathBuf};

/// Baseline non-dot directory names always ignored by default across Rust and
/// Swift. Dot-prefixed components (`.git`, `.build`, `.obsidian`, `.trash`,
/// `.venv`, etc.) are ignored unconditionally before rule evaluation.
pub const BASELINE_IGNORED_DIRS: &[&str] =
    &["node_modules", "DerivedData", "target", "__pycache__"];

/// Maximum bytes read from any single ignore file (256 KiB).
pub const MAX_IGNORE_FILE_BYTES: usize = 256 * 1024;

/// Maximum parsed rules accepted from a single ignore file.
pub const MAX_IGNORE_RULES_PER_FILE: usize = 2_048;

/// Maximum total parsed rules retained by one [`IgnoreEngine`] instance.
pub const MAX_TOTAL_IGNORE_RULES: usize = 8_192;

/// Maximum byte length of a single pattern line before it is skipped.
const MAX_PATTERN_BYTES: usize = 512;

/// Maximum pattern tokens in a single segment match (bounds DP work).
const MAX_SEGMENT_PATTERN_CHARS: usize = 256;

/// One compiled gitignore rule, scoped to `base_dir` (vault-relative, `""` for
/// root, or `"sub/dir"` without leading/trailing slashes).
#[derive(Debug, Clone)]
struct IgnoreRule {
    base_dir: String,
    negated: bool,
    dir_only: bool,
    anchored: bool,
    segments: Vec<PatternSegment>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum PatternSegment {
    /// Matches zero or more path segments (`**`).
    DoubleStar,
    /// Matches one path segment via glob tokens.
    Glob(Vec<GlobToken>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum GlobToken {
    Literal(char),
    AnyChar,
    AnySeq,
    CharClass {
        negated: bool,
        ranges: Vec<(char, char)>,
    },
}

/// Which ignore files an [`IgnoreEngine`] reads.
///
/// `.markdevignore` and [`BASELINE_IGNORED_DIRS`] always apply. Git's own
/// ignore files describe what a *repository* tracks, which is not what a
/// reader wants to see — a vault kept in Git routinely ignores its private
/// journal — so `.gitignore` and `.git/info/exclude` apply only when
/// [`honor_git_ignore`](Self::honor_git_ignore) is set. Off by default.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct IgnoreOptions {
    pub honor_git_ignore: bool,
}

/// Evaluates `.markdevignore` and [`BASELINE_IGNORED_DIRS`] under a
/// canonical vault root — plus `.gitignore` and `.git/info/exclude` when
/// [`IgnoreOptions::honor_git_ignore`] opts in.
#[derive(Debug)]
pub struct IgnoreEngine {
    root: PathBuf,
    options: IgnoreOptions,
    /// Baseline rules (lowest precedence, root-scoped, dir-only).
    baseline: Vec<IgnoreRule>,
    /// Loaded rules per vault-relative directory (`""` for root).
    dir_rules: HashMap<String, Vec<IgnoreRule>>,
    /// Total rules loaded across all files (excluding baseline).
    total_rules: usize,
}

impl IgnoreEngine {
    /// Creates an engine rooted at `canonical_root` with the default
    /// [`IgnoreOptions`]: `.markdevignore` and the baseline folders only.
    pub fn new(canonical_root: impl AsRef<Path>) -> Self {
        Self::with_options(canonical_root, IgnoreOptions::default())
    }

    /// Creates an engine rooted at `canonical_root` and loads the root-level
    /// ignore files `options` selects, without following any symlinks.
    pub fn with_options(canonical_root: impl AsRef<Path>, options: IgnoreOptions) -> Self {
        let root = canonical_root.as_ref().to_path_buf();
        let baseline = BASELINE_IGNORED_DIRS
            .iter()
            .filter_map(|name| parse_rule("", &format!("{name}/")))
            .collect();

        let mut engine = Self {
            root,
            options,
            baseline,
            dir_rules: HashMap::new(),
            total_rules: 0,
        };
        engine.ensure_dir_loaded("");
        engine
    }

    /// Loads `.markdevignore` (and `.gitignore` when opted in) for `rel_dir` (`""` for root,
    /// or `"a/b"` without leading/trailing slashes) if not already loaded.
    pub fn ensure_dir_loaded(&mut self, rel_dir: &str) {
        if self.dir_rules.contains_key(rel_dir) {
            return;
        }
        let mut rules = Vec::new();

        let git = self.options.honor_git_ignore;
        if rel_dir.is_empty() {
            // Lowest of the file-backed rules: `.git/info/exclude`.
            if git {
                if let Some(text) =
                    read_ignore_file_safely(&self.root, &[".git", "info", "exclude"])
                {
                    self.parse_into("", &text, &mut rules);
                }
                if let Some(text) = read_ignore_file_safely(&self.root, &[".gitignore"]) {
                    self.parse_into("", &text, &mut rules);
                }
            }
            if let Some(text) = read_ignore_file_safely(&self.root, &[".markdevignore"]) {
                self.parse_into("", &text, &mut rules);
            }
        } else {
            let mut components: Vec<&str> = rel_dir.split('/').filter(|s| !s.is_empty()).collect();
            if git {
                components.push(".gitignore");
                if let Some(text) = read_ignore_file_safely(&self.root, &components) {
                    self.parse_into(rel_dir, &text, &mut rules);
                }
                components.pop();
            }
            components.push(".markdevignore");
            if let Some(text) = read_ignore_file_safely(&self.root, &components) {
                self.parse_into(rel_dir, &text, &mut rules);
            }
        }

        self.dir_rules.insert(rel_dir.to_string(), rules);
    }

    fn parse_into(&mut self, base_dir: &str, text: &str, out: &mut Vec<IgnoreRule>) {
        let mut count_in_file = 0usize;
        for line in text.lines() {
            if count_in_file >= MAX_IGNORE_RULES_PER_FILE
                || self.total_rules >= MAX_TOTAL_IGNORE_RULES
            {
                break;
            }
            if let Some(rule) = parse_rule(base_dir, line) {
                out.push(rule);
                count_in_file += 1;
                self.total_rules += 1;
            }
        }
    }

    /// Evaluates whether a direct child entry (`rel_path`, `is_dir`) is ignored
    /// assuming all ancestor directories along `rel_path` have already been
    /// checked and loaded (used by the BFS vault scanner).
    pub fn is_entry_ignored(&self, rel_path: &str, is_dir: bool) -> bool {
        let normalized = rel_path.trim_matches('/');
        if normalized.is_empty() {
            return false;
        }
        // Any dot-prefixed path component is unconditionally ignored.
        if normalized
            .split('/')
            .any(|component| component.starts_with('.'))
        {
            return true;
        }
        self.evaluate_rules(normalized, is_dir)
    }

    /// Evaluates whether `relative_path` (e.g. `"vendor/pkg/README.md"` or
    /// `"dist"`) or any of its ancestor directories is ignored. Lazily loads
    /// `.gitignore` / `.markdevignore` for each ancestor directory.
    ///
    /// Used by FFI callers (`FileTree` and `Workspace`).
    pub fn is_ignored(&mut self, relative_path: &str, is_dir: bool) -> bool {
        let normalized = relative_path.replace('\\', "/");
        let normalized = normalized.trim_matches('/');
        if normalized.is_empty() {
            return false;
        }

        let parts: Vec<&str> = normalized.split('/').collect();
        if parts
            .iter()
            .any(|c| c.is_empty() || *c == "." || *c == "..")
        {
            return true;
        }
        // Dot-prefixed components are always ignored.
        if parts.iter().any(|c| c.starts_with('.')) {
            return true;
        }

        // Walk ancestors from root down: if any ancestor directory is ignored,
        // everything beneath it is ignored (matching Git semantics).
        self.ensure_dir_loaded("");
        let mut prefix = String::new();
        for (idx, part) in parts.iter().enumerate() {
            if !prefix.is_empty() {
                prefix.push('/');
            }
            prefix.push_str(part);
            let is_last = idx + 1 == parts.len();
            let entry_is_dir = if is_last { is_dir } else { true };
            if self.evaluate_rules(&prefix, entry_is_dir) {
                return true;
            }
            if !is_last {
                self.ensure_dir_loaded(&prefix);
            }
        }
        false
    }

    /// Evaluates baseline + ancestor directory rules in precedence order
    /// (last matching rule wins).
    fn evaluate_rules(&self, rel_path: &str, is_dir: bool) -> bool {
        let mut ignored = false;

        // 1. Baseline directory rules (lowest precedence).
        for rule in &self.baseline {
            if rule.matches(rel_path, is_dir) {
                ignored = !rule.negated;
            }
        }

        // 2. Root rules (`.markdevignore`, plus Git's files when opted in).
        if let Some(rules) = self.dir_rules.get("") {
            for rule in rules {
                if rule.matches(rel_path, is_dir) {
                    ignored = !rule.negated;
                }
            }
        }

        // 3. Ancestor directory rules from shallowest to deepest.
        for (idx, _) in rel_path.match_indices('/') {
            let ancestor = &rel_path[..idx];
            if let Some(rules) = self.dir_rules.get(ancestor) {
                for rule in rules {
                    if rule.matches(rel_path, is_dir) {
                        ignored = !rule.negated;
                    }
                }
            }
        }

        ignored
    }
}

/// Safely reads an ignore file located at `root / components...` without
/// following any symlink in any component, without blocking on FIFOs, and
/// capping the read at [`MAX_IGNORE_FILE_BYTES`].
fn read_ignore_file_safely(root: &Path, components: &[&str]) -> Option<String> {
    let mut current = root.to_path_buf();
    for (idx, part) in components.iter().enumerate() {
        if part.is_empty() || *part == "." || *part == ".." || part.contains('\0') {
            return None;
        }
        current.push(part);
        let meta = std::fs::symlink_metadata(&current).ok()?;
        if meta.file_type().is_symlink() {
            return None;
        }
        let is_last = idx + 1 == components.len();
        if is_last {
            if !meta.file_type().is_file() {
                return None;
            }
        } else if !meta.file_type().is_dir() {
            return None;
        }
    }

    let canonical = std::fs::canonicalize(&current).ok()?;
    if !canonical.starts_with(root) {
        return None;
    }

    let mut options = std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        const O_NOFOLLOW_ANY: i32 = 0x2000_0000;
        const O_NONBLOCK: i32 = 0x0004;
        options.custom_flags(O_NOFOLLOW_ANY | O_NONBLOCK);
    }

    let file = options.open(&canonical).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.file_type().is_file() {
        return None;
    }

    let capacity = usize::try_from(meta.len().min(MAX_IGNORE_FILE_BYTES as u64)).unwrap_or(0);
    let mut bytes = Vec::with_capacity(capacity);
    file.take(MAX_IGNORE_FILE_BYTES as u64)
        .read_to_end(&mut bytes)
        .ok()?;

    // Lossy UTF-8 decoding handles non-UTF-8 comments gracefully without
    // discarding valid ASCII rules in the same file.
    Some(String::from_utf8_lossy(&bytes).into_owned())
}

/// Validates that `value` is a clean relative path suitable for ignore checks.
pub fn is_valid_ignore_query_path(value: &str) -> bool {
    if value.is_empty() || value.contains('\0') {
        return false;
    }
    let path = Path::new(value);
    if path.is_absolute() {
        return false;
    }
    let mut has_any = false;
    for component in path.components() {
        match component {
            Component::Normal(_) => has_any = true,
            _ => return false,
        }
    }
    has_any
}

// ---------------------------------------------------------------------------
// Gitignore pattern parser & bounded matcher
// ---------------------------------------------------------------------------

fn parse_rule(base_dir: &str, raw_line: &str) -> Option<IgnoreRule> {
    let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
    if line.is_empty() || line.len() > MAX_PATTERN_BYTES {
        return None;
    }

    // Strip unescaped trailing spaces.
    let trimmed = strip_unescaped_trailing_spaces(line);
    if trimmed.is_empty() {
        return None;
    }

    // Comments start with unescaped `#`.
    if trimmed.starts_with('#') {
        return None;
    }

    let (negated, rest) = if let Some(after_bang) = trimmed.strip_prefix('!') {
        (true, after_bang)
    } else {
        (false, trimmed)
    };
    if rest.is_empty() {
        return None;
    }

    let (dir_only, rest) = if let Some(without_slash) = rest.strip_suffix('/') {
        // Ignore a bare `/` pattern.
        if without_slash.is_empty() {
            return None;
        }
        (true, without_slash)
    } else {
        (false, rest)
    };

    // Leading `/` or any remaining `/` anchors the pattern to `base_dir`.
    let (anchored, pattern) = if let Some(after_slash) = rest.strip_prefix('/') {
        (true, after_slash)
    } else if rest.contains('/') {
        (true, rest)
    } else {
        (false, rest)
    };

    if pattern.is_empty() {
        return None;
    }

    let mut segments = Vec::new();
    for raw_seg in pattern.split('/') {
        if raw_seg.is_empty() {
            continue;
        }
        if raw_seg == "**" {
            // Collapse consecutive `**` segments.
            if segments.last() != Some(&PatternSegment::DoubleStar) {
                segments.push(PatternSegment::DoubleStar);
            }
        } else {
            let tokens = compile_glob_segment(raw_seg)?;
            segments.push(PatternSegment::Glob(tokens));
        }
    }

    if segments.is_empty() {
        return None;
    }

    Some(IgnoreRule {
        base_dir: base_dir.to_string(),
        negated,
        dir_only,
        anchored,
        segments,
    })
}

fn strip_unescaped_trailing_spaces(s: &str) -> &str {
    let bytes = s.as_bytes();
    let mut end = bytes.len();
    while end > 0 && bytes[end - 1] == b' ' {
        // Count preceding backslashes.
        let mut backslashes = 0usize;
        let mut idx = end - 1;
        while idx > 0 && bytes[idx - 1] == b'\\' {
            backslashes += 1;
            idx -= 1;
        }
        if backslashes % 2 == 1 {
            // Escaped trailing space — keep it.
            break;
        }
        end -= 1;
    }
    &s[..end]
}

fn compile_glob_segment(segment: &str) -> Option<Vec<GlobToken>> {
    let chars: Vec<char> = segment.chars().collect();
    if chars.len() > MAX_SEGMENT_PATTERN_CHARS {
        return None;
    }
    let mut tokens = Vec::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        match chars[i] {
            '\\' => {
                if i + 1 < chars.len() {
                    tokens.push(GlobToken::Literal(chars[i + 1]));
                    i += 2;
                } else {
                    tokens.push(GlobToken::Literal('\\'));
                    i += 1;
                }
            }
            '*' => {
                // Collapse consecutive `*` into one `AnySeq`.
                if tokens.last() != Some(&GlobToken::AnySeq) {
                    tokens.push(GlobToken::AnySeq);
                }
                i += 1;
            }
            '?' => {
                tokens.push(GlobToken::AnyChar);
                i += 1;
            }
            '[' => {
                if let Some((token, next_i)) = parse_char_class(&chars, i) {
                    tokens.push(token);
                    i = next_i;
                } else {
                    tokens.push(GlobToken::Literal('['));
                    i += 1;
                }
            }
            ch => {
                tokens.push(GlobToken::Literal(ch));
                i += 1;
            }
        }
    }
    Some(tokens)
}

fn parse_char_class(chars: &[char], start: usize) -> Option<(GlobToken, usize)> {
    let mut i = start + 1;
    if i >= chars.len() {
        return None;
    }
    let negated = if chars[i] == '!' || chars[i] == '^' {
        i += 1;
        true
    } else {
        false
    };
    let mut ranges = Vec::new();
    let first = i;
    while i < chars.len() {
        if chars[i] == ']' && i > first {
            return Some((GlobToken::CharClass { negated, ranges }, i + 1));
        }
        let ch = if chars[i] == '\\' && i + 1 < chars.len() {
            i += 1;
            chars[i]
        } else {
            chars[i]
        };
        if i + 2 < chars.len() && chars[i + 1] == '-' && chars[i + 2] != ']' {
            let end_ch = if chars[i + 2] == '\\' && i + 3 < chars.len() {
                i += 3;
                chars[i]
            } else {
                i += 2;
                chars[i]
            };
            let (lo, hi) = if ch <= end_ch {
                (ch, end_ch)
            } else {
                (end_ch, ch)
            };
            ranges.push((lo, hi));
        } else {
            ranges.push((ch, ch));
        }
        i += 1;
    }
    None
}

impl IgnoreRule {
    fn matches(&self, vault_rel_path: &str, is_dir: bool) -> bool {
        if self.dir_only && !is_dir {
            return false;
        }
        // Scope `vault_rel_path` to `self.base_dir`.
        let scoped = if self.base_dir.is_empty() {
            vault_rel_path
        } else if let Some(rest) = vault_rel_path.strip_prefix(&self.base_dir) {
            match rest.strip_prefix('/') {
                Some(inner) if !inner.is_empty() => inner,
                _ => return false,
            }
        } else {
            return false;
        };

        if !self.anchored {
            // Unanchored single-segment rule matches the basename.
            let basename = scoped.rsplit('/').next().unwrap_or(scoped);
            return match self.segments.first() {
                Some(PatternSegment::DoubleStar) => true,
                Some(PatternSegment::Glob(tokens)) => match_glob_segment(tokens, basename),
                None => false,
            };
        }

        let path_segments: Vec<&str> = scoped.split('/').collect();
        match_segments(&self.segments, &path_segments)
    }
}

/// Iterative DP segment matching supporting `**` without exponential
/// backtracking.
fn match_segments(pattern: &[PatternSegment], path: &[&str]) -> bool {
    let m = pattern.len();
    let n = path.len();
    // dp[j] = whether pattern[..i] matches path[..j].
    let mut prev = vec![false; n + 1];
    let mut curr = vec![false; n + 1];
    prev[0] = true;

    for seg in pattern {
        curr.fill(false);
        match seg {
            PatternSegment::DoubleStar => {
                // `**` matches 0 or more path segments.
                let mut seen_true = false;
                for j in 0..=n {
                    if prev[j] {
                        seen_true = true;
                    }
                    curr[j] = seen_true;
                }
            }
            PatternSegment::Glob(tokens) => {
                for j in 0..n {
                    if prev[j] && match_glob_segment(tokens, path[j]) {
                        curr[j + 1] = true;
                    }
                }
            }
        }
        std::mem::swap(&mut prev, &mut curr);
        if m == 0 {
            break;
        }
    }
    prev[n]
}

/// Linear-time two-pointer glob matcher for one path segment (`*`, `?`, `[...]`).
fn match_glob_segment(tokens: &[GlobToken], text: &str) -> bool {
    let chars: Vec<char> = text.chars().collect();
    let mut ti = 0usize;
    let mut ci = 0usize;
    let mut star_ti: Option<usize> = None;
    let mut star_ci = 0usize;

    while ci < chars.len() {
        if ti < tokens.len() {
            match &tokens[ti] {
                GlobToken::AnySeq => {
                    star_ti = Some(ti);
                    star_ci = ci;
                    ti += 1;
                    continue;
                }
                GlobToken::AnyChar => {
                    ti += 1;
                    ci += 1;
                    continue;
                }
                GlobToken::Literal(expected) if *expected == chars[ci] => {
                    ti += 1;
                    ci += 1;
                    continue;
                }
                GlobToken::CharClass { negated, ranges } => {
                    let ch = chars[ci];
                    let in_set = ranges.iter().any(|&(lo, hi)| ch >= lo && ch <= hi);
                    if in_set != *negated {
                        ti += 1;
                        ci += 1;
                        continue;
                    }
                }
                _ => {}
            }
        }
        if let Some(st) = star_ti {
            star_ci += 1;
            ci = star_ci;
            ti = st + 1;
        } else {
            return false;
        }
    }

    while ti < tokens.len() && tokens[ti] == GlobToken::AnySeq {
        ti += 1;
    }
    ti == tokens.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn glob_matching_handles_wildcards_and_classes() {
        let rule = parse_rule("", "*.min.js").unwrap();
        assert!(rule.matches("app.min.js", false));
        assert!(rule.matches("dir/app.min.js", false));
        assert!(!rule.matches("app.js", false));

        let class_rule = parse_rule("", "note-[0-9].md").unwrap();
        assert!(class_rule.matches("note-5.md", false));
        assert!(!class_rule.matches("note-a.md", false));
    }

    #[test]
    fn double_star_and_anchoring_follow_gitignore_rules() {
        let anchored = parse_rule("", "/dist").unwrap();
        assert!(anchored.matches("dist", true));
        assert!(!anchored.matches("sub/dist", true));

        let double_star = parse_rule("", "a/**/b").unwrap();
        assert!(double_star.matches("a/b", false));
        assert!(double_star.matches("a/x/b", false));
        assert!(double_star.matches("a/x/y/b", false));
        assert!(!double_star.matches("a/x/c", false));

        let dir_only = parse_rule("", "vendor/").unwrap();
        assert!(dir_only.matches("vendor", true));
        assert!(dir_only.matches("pkg/vendor", true));
        assert!(!dir_only.matches("vendor", false));
    }
}
