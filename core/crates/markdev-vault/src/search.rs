//! Full-text search over the vault.
//!
//! A hand-rolled inverted index rather than a search-engine dependency. A
//! personal vault is thousands of notes, not millions of documents; at that
//! scale this is instant, and it keeps the crate free of a large dependency
//! whose features would go unused.
//!
//! # Structural sharing and incremental updates
//!
//! Postings are sharded into 256 buckets keyed by the first UTF-8 byte of the
//! lowercase token, with each bucket and each sorted posting list wrapped in
//! `Arc`. Cloning `SearchIndex` for a new `VaultSnapshot` copies only 256
//! `Arc` pointers; incremental note updates use `Arc::make_mut` so untouched
//! buckets and untouched posting lists are shared across snapshots without
//! copying. Prefix matching only visits the single bucket matching the
//! prefix's first byte and stops via `BTreeMap::range` as soon as keys no
//! longer match.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::ops::{Bound, ControlFlow};
use std::sync::Arc;

use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};

use super::index::{NoteId, SearchHit};
use super::note::Note;

/// Maximum compiled NFA/DFA size for structured vault search regexes (2 MiB).
const MAX_REGEX_SIZE_BYTES: usize = 2 * 1024 * 1024;
/// Maximum number of matches returned by a structured vault search.
pub const MAX_STRUCTURED_SEARCH_RESULTS: usize = 1_000;
/// Maximum display characters for a single matched line snippet.
const MAX_LINE_SNIPPET_CHARS: usize = 240;

/// Structured query options for vault-wide full-text search and replace.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultSearchQuery {
    pub query: String,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default)]
    pub whole_word: bool,
    #[serde(default)]
    pub regex: bool,
    #[serde(default)]
    pub path_prefix: Option<String>,
    #[serde(default)]
    pub tag: Option<String>,
    #[serde(default)]
    pub replace_with: Option<String>,
    #[serde(default)]
    pub limit: Option<u32>,
}

/// One matched occurrence inside a note, with UTF-16 offsets for the editor.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultSearchMatch {
    /// 1-based line number in the note.
    pub line: u32,
    /// UTF-16 offset of the match start in the full note text.
    pub offset: u32,
    /// UTF-16 length of the match in the full note text.
    pub length: u32,
    /// Bounded display snippet for the matched line.
    pub line_text: String,
    /// UTF-16 start offset of the match inside `line_text`.
    pub match_start: u32,
    /// UTF-16 end offset of the match inside `line_text`.
    pub match_end: u32,
    /// Computed replacement text when `replace_with` was provided.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub replacement: Option<String>,
}

/// All matches within one note, ordered by offset.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultSearchFileGroup {
    pub path: String,
    pub title: String,
    /// [`text_fingerprint`] of the exact text these matches were found in.
    /// Replace refuses a file whose disk text no longer has this fingerprint,
    /// because its offsets and its preview describe a different document.
    pub fingerprint: String,
    pub matches: Vec<VaultSearchMatch>,
}

/// Structured response for vault-wide search.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultSearchResponse {
    pub files: Vec<VaultSearchFileGroup>,
    pub total_matches: u32,
    pub truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// Compiles a linear-time `Regex` from a structured query, enforcing size bounds.
pub(crate) fn compile_matcher(query: &VaultSearchQuery) -> Result<Option<Regex>, String> {
    if query.query.is_empty() {
        return Ok(None);
    }
    let core = if query.regex {
        query.query.clone()
    } else {
        regex::escape(&query.query)
    };
    let pattern = if query.whole_word {
        format!(r"\b(?:{core})\b")
    } else {
        core
    };
    RegexBuilder::new(&pattern)
        .case_insensitive(!query.case_sensitive)
        .multi_line(true)
        .size_limit(MAX_REGEX_SIZE_BYTES)
        .dfa_size_limit(MAX_REGEX_SIZE_BYTES)
        .build()
        .map(Some)
        .map_err(|error| error.to_string())
}

/// Whether `note` passes the optional path prefix and tag filters.
pub(crate) fn note_matches_filters(note: &Note, query: &VaultSearchQuery) -> bool {
    if let Some(raw_prefix) = query.path_prefix.as_deref() {
        let trimmed = raw_prefix.trim().trim_start_matches('/');
        if !trimmed.is_empty() {
            let needle = trimmed.to_lowercase();
            let path_lower = note.path.to_lowercase();
            if !path_lower.starts_with(&needle) {
                return false;
            }
        }
    }
    if let Some(raw_tag) = query.tag.as_deref() {
        let trimmed = raw_tag.trim().trim_start_matches('#');
        if !trimmed.is_empty() {
            let needle = trimmed.to_lowercase();
            let hierarchical_prefix = format!("{needle}/");
            let has_tag = note.tags.iter().any(|existing| {
                let lower = existing.to_lowercase();
                lower == needle || lower.starts_with(&hierarchical_prefix)
            });
            if !has_tag {
                return false;
            }
        }
    }
    true
}

/// Computes the replacement string for a single regex match.
pub(crate) fn expand_replacement(
    captures: &regex::Captures<'_>,
    replacement: &str,
    is_regex: bool,
) -> String {
    if is_regex {
        let mut out = String::new();
        captures.expand(replacement, &mut out);
        out
    } else {
        replacement.to_string()
    }
}

/// A content fingerprint: FNV-1a 64 over the UTF-8 bytes, plus the length.
/// Not a security boundary — it answers "is this still the text the preview
/// searched", for which an accidental collision would need both the same
/// length and the same 64-bit hash.
pub fn text_fingerprint(text: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in text.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{hash:016x}-{}", text.len())
}

/// One match, found the way both the preview and Replace find them.
pub(crate) struct LineMatch<'t> {
    /// 1-based line number.
    pub line_number: u32,
    /// Byte offset of the line's first character in the whole text.
    pub line_start_byte: usize,
    /// UTF-16 offset of the line's first character in the whole text.
    pub line_start_utf16: u32,
    /// The line, without its `\n` and without a trailing `\r`.
    pub line_text: &'t str,
    /// Captures against `line_text`.
    pub captures: regex::Captures<'t>,
}

impl LineMatch<'_> {
    pub(crate) fn matched(&self) -> regex::Match<'_> {
        self.captures
            .get(0)
            .expect("capture group 0 is always the whole match")
    }
}

/// Visits every match of `matcher` in `text` line by line, with each line's
/// `\n` and trailing `\r` outside the haystack — so a pattern never spans a
/// line break, and `$` matches before a CRLF exactly as before an LF.
///
/// This is the one matcher: the preview's list and Replace's edits both come
/// from it, so Replace cannot change text the reader was never shown.
pub(crate) fn for_each_line_match<'t>(
    text: &'t str,
    matcher: &Regex,
    mut visit: impl FnMut(LineMatch<'t>) -> ControlFlow<()>,
) -> ControlFlow<()> {
    let mut line_number: u32 = 1;
    let mut line_start_utf16: u32 = 0;
    let mut byte_cursor: usize = 0;
    loop {
        let remaining = &text[byte_cursor..];
        let (line_end_rel, newline_bytes) = match remaining.find('\n') {
            Some(pos) => (pos, 1usize),
            None => (remaining.len(), 0usize),
        };
        let raw_line = &remaining[..line_end_rel];
        let line_text = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        for captures in matcher.captures_iter(line_text) {
            visit(LineMatch {
                line_number,
                line_start_byte: byte_cursor,
                line_start_utf16,
                line_text,
                captures,
            })?;
        }
        if newline_bytes == 0 {
            return ControlFlow::Continue(());
        }
        let full_line_bytes = line_end_rel + newline_bytes;
        line_start_utf16 = line_start_utf16
            .saturating_add(remaining[..full_line_bytes].encode_utf16().count() as u32);
        line_number = line_number.saturating_add(1);
        byte_cursor += full_line_bytes;
    }
}

const BUCKET_COUNT: usize = 256;

type PostingList = Arc<Vec<NoteId>>;
type PostingBucket = Arc<BTreeMap<Arc<str>, PostingList>>;

/// Token to the notes containing it, with copy-on-write structural sharing.
#[derive(Debug, Clone)]
pub struct SearchIndex {
    /// 256 buckets keyed by `token.as_bytes()[0]`.
    buckets: Box<[PostingBucket; BUCKET_COUNT]>,
    /// Secondary postings for `-`-split sub-tokens of hyphenated tokens.
    ///
    /// `tokenize` keeps `-` inside word tokens (so queries like
    /// `needle-after-nul` match verbatim), whereas `unlinked_mentions` treats
    /// `-` as a word boundary (so `Alpha-Beta` mentions `Alpha`). Indexing
    /// hyphen sub-tokens separately lets `unlinked_mentions` pre-filter
    /// candidates with zero false negatives while leaving `SearchIndex::query`
    /// semantics unchanged.
    hyphen_subtokens: PostingBucket,
}

impl Default for SearchIndex {
    fn default() -> Self {
        let empty_bucket: PostingBucket = Arc::new(BTreeMap::new());
        let buckets: Vec<PostingBucket> = (0..BUCKET_COUNT)
            .map(|_| Arc::clone(&empty_bucket))
            .collect();
        let buckets: Box<[PostingBucket; BUCKET_COUNT]> = buckets
            .into_boxed_slice()
            .try_into()
            .expect("256 search buckets");
        Self {
            buckets,
            hyphen_subtokens: empty_bucket,
        }
    }
}

pub(crate) type NoteTokenList = Arc<[Arc<str>]>;

impl SearchIndex {
    /// Builds a fresh search index from notes paired with their stable IDs.
    pub(crate) fn build_indexed<'a>(
        notes: impl IntoIterator<Item = (NoteId, &'a Note)>,
    ) -> (SearchIndex, Vec<(NoteId, NoteTokenList)>) {
        let mut raw_buckets: Vec<BTreeMap<Arc<str>, Vec<NoteId>>> =
            (0..BUCKET_COUNT).map(|_| BTreeMap::new()).collect();
        let mut raw_hyphens: BTreeMap<Arc<str>, Vec<NoteId>> = BTreeMap::new();
        let mut per_note_tokens = Vec::new();

        for (id, note) in notes {
            let tokens = note_tokens(note);
            for token in tokens.iter() {
                let bucket_idx = bucket_for(token);
                let list = raw_buckets[bucket_idx]
                    .entry(Arc::clone(token))
                    .or_default();
                if list.last().copied() != Some(id) {
                    list.push(id);
                }
                if token.contains('-') {
                    for sub in token.split('-').filter(|part| !part.is_empty()) {
                        let sub_key: Arc<str> = Arc::from(sub);
                        let sub_list = raw_hyphens.entry(sub_key).or_default();
                        if sub_list.last().copied() != Some(id) {
                            sub_list.push(id);
                        }
                    }
                }
            }
            per_note_tokens.push((id, tokens));
        }

        let buckets: Vec<PostingBucket> = raw_buckets
            .into_iter()
            .map(|mut map| {
                for list in map.values_mut() {
                    list.sort_unstable();
                    list.dedup();
                }
                Arc::new(
                    map.into_iter()
                        .map(|(k, v)| (k, Arc::new(v)))
                        .collect::<BTreeMap<_, _>>(),
                )
            })
            .collect();
        let buckets: Box<[PostingBucket; BUCKET_COUNT]> = buckets
            .into_boxed_slice()
            .try_into()
            .expect("256 search buckets");

        for list in raw_hyphens.values_mut() {
            list.sort_unstable();
            list.dedup();
        }
        let hyphen_subtokens = Arc::new(
            raw_hyphens
                .into_iter()
                .map(|(k, v)| (k, Arc::new(v)))
                .collect::<BTreeMap<_, _>>(),
        );

        (
            SearchIndex {
                buckets,
                hyphen_subtokens,
            },
            per_note_tokens,
        )
    }

    /// Incrementally updates postings for a single note using copy-on-write.
    ///
    /// Both `old_tokens` and `new_tokens` must be sorted and deduplicated
    /// (as produced by [`note_tokens`]). Unchanged tokens are skipped entirely.
    pub(crate) fn update_note(
        &mut self,
        id: NoteId,
        old_tokens: &[Arc<str>],
        new_tokens: &[Arc<str>],
    ) {
        let mut i = 0;
        let mut j = 0;
        let mut removed_hyphens: BTreeSet<&str> = BTreeSet::new();
        let mut added_hyphens: BTreeSet<&str> = BTreeSet::new();

        while i < old_tokens.len() && j < new_tokens.len() {
            match old_tokens[i].as_ref().cmp(new_tokens[j].as_ref()) {
                std::cmp::Ordering::Equal => {
                    i += 1;
                    j += 1;
                }
                std::cmp::Ordering::Less => {
                    self.remove_posting(&old_tokens[i], id);
                    collect_hyphen_parts(&old_tokens[i], &mut removed_hyphens);
                    i += 1;
                }
                std::cmp::Ordering::Greater => {
                    self.insert_posting(&new_tokens[j], id);
                    collect_hyphen_parts(&new_tokens[j], &mut added_hyphens);
                    j += 1;
                }
            }
        }
        while i < old_tokens.len() {
            self.remove_posting(&old_tokens[i], id);
            collect_hyphen_parts(&old_tokens[i], &mut removed_hyphens);
            i += 1;
        }
        while j < new_tokens.len() {
            self.insert_posting(&new_tokens[j], id);
            collect_hyphen_parts(&new_tokens[j], &mut added_hyphens);
            j += 1;
        }

        if !removed_hyphens.is_empty() || !added_hyphens.is_empty() {
            // Reconcile hyphen sub-tokens against the note's full remaining
            // hyphenated tokens so removing `foo-bar` does not drop `foo`
            // while `foo-baz` is still present in the same note.
            let mut still_present: BTreeSet<&str> = BTreeSet::new();
            for token in new_tokens {
                collect_hyphen_parts(token, &mut still_present);
            }
            for sub in removed_hyphens {
                if !still_present.contains(sub) {
                    remove_from_bucket(&mut self.hyphen_subtokens, sub, id);
                }
            }
            for sub in added_hyphens {
                insert_into_bucket(&mut self.hyphen_subtokens, Arc::from(sub), id);
            }
        }
    }

    /// Removes all postings for `id`.
    pub(crate) fn remove_note(&mut self, id: NoteId, old_tokens: &[Arc<str>]) {
        self.update_note(id, old_tokens, &[]);
    }

    fn insert_posting(&mut self, token: &Arc<str>, id: NoteId) {
        let bucket = &mut self.buckets[bucket_for(token)];
        insert_into_bucket(bucket, Arc::clone(token), id);
    }

    fn remove_posting(&mut self, token: &str, id: NoteId) {
        let bucket = &mut self.buckets[bucket_for(token)];
        remove_from_bucket(bucket, token, id);
    }

    /// Number of shared bucket pointers between two `SearchIndex` instances.
    pub fn shared_bucket_count(&self, other: &SearchIndex) -> usize {
        self.buckets
            .iter()
            .zip(other.buckets.iter())
            .filter(|(a, b)| Arc::ptr_eq(a, b))
            .count()
    }

    /// Pre-filters candidate notes that could contain `name` as a whole word.
    ///
    /// Returns `None` when `name` has no safe whole-word token (for example
    /// pure punctuation, CJK, or Unicode combining-mark edge cases), signalling
    /// that the caller should fall back to scanning all unlinked notes.
    pub(crate) fn mention_candidates(&self, name: &str) -> Option<Vec<NoteId>> {
        let tokens = safe_mention_tokens(name)?;
        if tokens.is_empty() {
            return None;
        }

        let mut lists: Vec<Vec<NoteId>> = Vec::with_capacity(tokens.len());
        for token in &tokens {
            let exact = self.buckets[bucket_for(token)].get(token.as_str());
            let hyphen = self.hyphen_subtokens.get(token.as_str());
            let merged = match (exact, hyphen) {
                (None, None) => return Some(Vec::new()),
                (Some(a), None) => a.as_ref().clone(),
                (None, Some(b)) => b.as_ref().clone(),
                (Some(a), Some(b)) => merge_sorted_unique(a, b),
            };
            if merged.is_empty() {
                return Some(Vec::new());
            }
            lists.push(merged);
        }

        // Intersect smallest posting list first to minimize work.
        lists.sort_by_key(Vec::len);
        let mut iter = lists.into_iter();
        let mut acc = iter.next().unwrap_or_default();
        for next in iter {
            acc = intersect_sorted(&acc, &next);
            if acc.is_empty() {
                break;
            }
        }
        Some(acc)
    }

    /// Notes matching every token in `query`, best first.
    ///
    /// Terms are ANDed: searching `rust parser` should mean notes about a
    /// Rust parser, not every note mentioning either word. The last token is
    /// matched as a prefix so results narrow while still being typed.
    pub(crate) fn query(
        &self,
        query: &str,
        notes_by_id: &[Option<Arc<Note>>],
        limit: usize,
    ) -> Vec<SearchHit> {
        let tokens = tokenize(query);
        if tokens.is_empty() || limit == 0 {
            return Vec::new();
        }

        let mut candidates: Option<HashSet<NoteId>> = None;
        for (position, token) in tokens.iter().enumerate() {
            let is_last = position == tokens.len() - 1;
            let matches = if is_last {
                self.prefix_matches(token)
            } else {
                self.buckets[bucket_for(token)]
                    .get(token.as_str())
                    .map(|list| list.iter().copied().collect::<HashSet<NoteId>>())
                    .unwrap_or_default()
            };

            candidates = Some(match candidates {
                None => matches,
                Some(existing) => existing.intersection(&matches).copied().collect(),
            });

            if candidates.as_ref().is_some_and(HashSet::is_empty) {
                return Vec::new();
            }
        }

        let mut hits: Vec<SearchHit> = candidates
            .unwrap_or_default()
            .into_iter()
            .filter_map(|id| {
                let note = notes_by_id.get(id as usize)?.as_ref()?;
                let (line, context) = snippet(&note.text, &tokens)?;
                let mut score = 0u32;
                // A title match is a much stronger signal than a body match.
                // The body is lowered once here, not once per token: this ran
                // on the palette's keystroke path, and a long note paid a
                // full-case-fold per term for nothing.
                let title = note.title.to_lowercase();
                let body = note.text.to_lowercase();
                for token in &tokens {
                    if title.contains(token.as_str()) {
                        score += 40;
                    }
                    score += body.matches(token.as_str()).count().min(20) as u32;
                }
                Some(SearchHit {
                    path: note.path.clone(),
                    title: note.title.clone(),
                    context,
                    line,
                    score,
                })
            })
            .collect();

        hits.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.path.cmp(&b.path)));
        hits.truncate(limit);
        hits
    }

    /// Structured full-text search returning multiple matches per note grouped
    /// by file, with exact 1-based line numbers and UTF-16 offsets.
    pub fn query_structured(
        &self,
        query: &VaultSearchQuery,
        notes: &[Arc<Note>],
    ) -> VaultSearchResponse {
        let matcher = match compile_matcher(query) {
            Ok(Some(matcher)) => matcher,
            Ok(None) => return VaultSearchResponse::default(),
            Err(error) => {
                return VaultSearchResponse {
                    error: Some(error),
                    ..VaultSearchResponse::default()
                };
            }
        };

        let limit = query
            .limit
            .map(|value| (value as usize).min(MAX_STRUCTURED_SEARCH_RESULTS))
            .unwrap_or(MAX_STRUCTURED_SEARCH_RESULTS);
        if limit == 0 {
            return VaultSearchResponse::default();
        }

        let mut sorted_indices: Vec<usize> = notes
            .iter()
            .enumerate()
            .filter(|(_, note)| note_matches_filters(note, query))
            .map(|(index, _)| index)
            .collect();
        sorted_indices.sort_by(|&a, &b| notes[a].path.cmp(&notes[b].path));

        let mut files: Vec<VaultSearchFileGroup> = Vec::new();
        let mut total_matches: usize = 0;
        let mut truncated = false;

        for index in sorted_indices {
            let note = &notes[index];
            let mut note_matches: Vec<VaultSearchMatch> = Vec::new();
            let flow = for_each_line_match(&note.text, &matcher, |found| {
                if total_matches >= limit {
                    truncated = true;
                    return ControlFlow::Break(());
                }
                let matched = found.matched();
                let line = found.line_text;
                let prefix_utf16 = line[..matched.start()].encode_utf16().count() as u32;
                let length_utf16 = matched.as_str().encode_utf16().count() as u32;
                let (line_text, match_start, match_end) =
                    format_line_snippet(line, matched.start(), matched.end());
                let replacement = query
                    .replace_with
                    .as_deref()
                    .map(|rep| expand_replacement(&found.captures, rep, query.regex));
                note_matches.push(VaultSearchMatch {
                    line: found.line_number,
                    offset: found.line_start_utf16.saturating_add(prefix_utf16),
                    length: length_utf16,
                    line_text,
                    match_start,
                    match_end,
                    replacement,
                });
                total_matches += 1;
                ControlFlow::Continue(())
            });

            if !note_matches.is_empty() {
                files.push(VaultSearchFileGroup {
                    path: note.path.clone(),
                    title: note.title.clone(),
                    fingerprint: text_fingerprint(&note.text),
                    matches: note_matches,
                });
            }
            if flow.is_break() {
                break;
            }
        }

        VaultSearchResponse {
            files,
            total_matches: total_matches as u32,
            truncated,
            error: None,
        }
    }

    fn prefix_matches(&self, prefix: &str) -> HashSet<NoteId> {
        let mut matches = HashSet::new();
        if prefix.is_empty() {
            return matches;
        }
        let bucket = &self.buckets[bucket_for(prefix)];
        for (token, notes) in bucket.range::<str, _>((Bound::Included(prefix), Bound::Unbounded)) {
            if !token.starts_with(prefix) {
                break;
            }
            matches.extend(notes.iter().copied());
        }
        matches
    }
}

/// Sorted, deduplicated token set for a note (body + title).
pub(crate) fn note_tokens(note: &Note) -> Arc<[Arc<str>]> {
    let mut set: BTreeSet<String> = BTreeSet::new();
    for token in tokenize(&note.text) {
        set.insert(token);
    }
    // Titles are indexed separately so a note is findable by name
    // even when the name never appears in its body.
    for token in tokenize(&note.title) {
        set.insert(token);
    }
    set.into_iter().map(Arc::<str>::from).collect()
}

fn bucket_for(token: &str) -> usize {
    token.as_bytes().first().copied().unwrap_or(0) as usize
}

fn collect_hyphen_parts<'a>(token: &'a str, out: &mut BTreeSet<&'a str>) {
    if token.contains('-') {
        for part in token.split('-') {
            if !part.is_empty() {
                out.insert(part);
            }
        }
    }
}

fn insert_into_bucket(bucket: &mut PostingBucket, key: Arc<str>, id: NoteId) {
    // Fast path: already present -> no Arc::make_mut copy needed.
    if let Some(existing) = bucket.get(key.as_ref()) {
        if existing.binary_search(&id).is_ok() {
            return;
        }
    }
    let map = Arc::make_mut(bucket);
    let entry = map
        .entry(key)
        .or_insert_with(|| Arc::new(Vec::with_capacity(1)));
    let list = Arc::make_mut(entry);
    if let Err(pos) = list.binary_search(&id) {
        list.insert(pos, id);
    }
}

fn remove_from_bucket(bucket: &mut PostingBucket, key: &str, id: NoteId) {
    // Fast path: absent -> no Arc::make_mut copy needed.
    let Some(existing) = bucket.get(key) else {
        return;
    };
    if existing.binary_search(&id).is_err() {
        return;
    }
    let map = Arc::make_mut(bucket);
    let remove_key = if let Some(entry) = map.get_mut(key) {
        let list = Arc::make_mut(entry);
        if let Ok(pos) = list.binary_search(&id) {
            list.remove(pos);
        }
        list.is_empty()
    } else {
        false
    };
    if remove_key {
        map.remove(key);
    }
}

fn merge_sorted_unique(a: &[NoteId], b: &[NoteId]) -> Vec<NoteId> {
    let mut out = Vec::with_capacity(a.len() + b.len());
    let (mut i, mut j) = (0, 0);
    while i < a.len() && j < b.len() {
        match a[i].cmp(&b[j]) {
            std::cmp::Ordering::Less => {
                out.push(a[i]);
                i += 1;
            }
            std::cmp::Ordering::Greater => {
                out.push(b[j]);
                j += 1;
            }
            std::cmp::Ordering::Equal => {
                out.push(a[i]);
                i += 1;
                j += 1;
            }
        }
    }
    out.extend_from_slice(&a[i..]);
    out.extend_from_slice(&b[j..]);
    out
}

fn intersect_sorted(a: &[NoteId], b: &[NoteId]) -> Vec<NoteId> {
    let mut out = Vec::with_capacity(a.len().min(b.len()));
    let (mut i, mut j) = (0, 0);
    while i < a.len() && j < b.len() {
        match a[i].cmp(&b[j]) {
            std::cmp::Ordering::Less => i += 1,
            std::cmp::Ordering::Greater => j += 1,
            std::cmp::Ordering::Equal => {
                out.push(a[i]);
                i += 1;
                j += 1;
            }
        }
    }
    out
}

/// Extracts non-CJK whole-word tokens from `name` that are guaranteed to appear
/// in `postings ∪ hyphen_subtokens` whenever `find_whole_word(text, name)`
/// matches. Returns `None` if `name` has combining-mark / CJK-only / empty
/// edge cases where scanning all notes is required for exactness.
fn safe_mention_tokens(name: &str) -> Option<Vec<String>> {
    if name.is_empty() {
        return None;
    }
    // Combining marks or characters whose lowercase expansion introduces
    // non-alphanumeric marks (such as Turkish 'İ' -> "i\u{307}") can split
    // differently in `tokenize` vs `find_whole_word`; fall back to scanning.
    for ch in name.chars() {
        if is_cjk(ch) {
            return None;
        }
        if ch.is_alphanumeric() || ch == '_' {
            if ch
                .to_lowercase()
                .any(|folded| !(folded.is_alphanumeric() || folded == '_'))
            {
                return None;
            }
        } else if !ch.is_whitespace() && !ch.is_ascii_punctuation() {
            return None;
        }
    }

    let mut tokens = Vec::new();
    let mut run = String::new();
    for ch in name.chars() {
        if ch.is_alphanumeric() || ch == '_' {
            run.push(ch);
        } else if !run.is_empty() {
            tokens.push(run.to_lowercase());
            run.clear();
        }
    }
    if !run.is_empty() {
        tokens.push(run.to_lowercase());
    }
    tokens.sort();
    tokens.dedup();
    if tokens.is_empty() {
        None
    } else {
        Some(tokens)
    }
}

/// Splits text into lowercase tokens, with CJK runs as overlapping bigrams.
///
/// Chinese, Japanese, and Korean carry no spaces, so the old splitter saw one
/// whole paragraph as a single token and a query for any word inside it
/// matched nothing — the index answered only queries that quoted the entire
/// paragraph back. Bigrams are the standard fix: every adjacent pair becomes
/// a token, so a two-character query hits its own pair exactly. Latin and
/// CJK runs are flushed separately, so `中文note` indexes both spellings.
fn tokenize(text: &str) -> Vec<String> {
    #[derive(Clone, Copy, PartialEq)]
    enum Script {
        Word,
        Cjk,
    }

    fn flush(run: &mut String, script: Script, out: &mut Vec<String>) {
        if !run.is_empty() {
            match script {
                Script::Word => out.push(run.to_lowercase()),
                // One character alone still becomes a token, so single-kanji
                // queries have something exact to land on.
                Script::Cjk if run.chars().count() == 1 => out.push(run.to_lowercase()),
                Script::Cjk => {
                    let chars: Vec<char> = run.chars().collect();
                    for pair in chars.windows(2) {
                        let bigram: String = pair.iter().collect();
                        out.push(bigram.to_lowercase());
                    }
                }
            }
        }
        run.clear();
    }

    let mut tokens = Vec::new();
    let mut run = String::new();
    let mut script: Option<Script> = None;

    for ch in text.chars() {
        let next = if is_cjk(ch) {
            Some(Script::Cjk)
        } else if ch.is_alphanumeric() || ch == '_' || ch == '-' {
            Some(Script::Word)
        } else {
            None
        };

        match (script, next) {
            (_, None) => {
                if let Some(seen) = script {
                    flush(&mut run, seen, &mut tokens);
                    script = None;
                }
            }
            (Some(seen), Some(incoming)) if seen != incoming => {
                flush(&mut run, seen, &mut tokens);
                run.push(ch);
                script = Some(incoming);
            }
            (_, Some(incoming)) => {
                run.push(ch);
                script = Some(incoming);
            }
        }
    }
    if let Some(last) = script {
        flush(&mut run, last, &mut tokens);
    }
    tokens
}

/// Whether `ch` belongs to a script written without spaces between words.
fn is_cjk(ch: char) -> bool {
    matches!(
        ch as u32,
        0x1100..=0x11FF      // Hangul Jamo
            | 0x2E80..=0x9FFF    // Han, kana, CJK punctuation blocks
            | 0xAC00..=0xD7AF    // Hangul syllables
            | 0xF900..=0xFAFF    // CJK compatibility ideographs
            | 0xFF66..=0xFF9D    // Halfwidth katakana
    )
}

/// The line that mentions the most query terms, with its 1-based number.
///
/// The first line mentioning *anything* used to win, which put a passing
/// mention of one term where the reader wanted the paragraph that tied the
/// terms together. Distinct terms matched decides; total occurrences breaks
/// ties within a line; earliest line breaks the rest — all deterministic.
fn snippet(text: &str, tokens: &[String]) -> Option<(u32, String)> {
    let mut best: Option<(usize, usize, usize)> = None; // (distinct, occurrences, line index)
    let mut best_line = "";

    for (index, line) in text.lines().enumerate() {
        let lower = line.to_lowercase();
        let mut distinct = 0;
        let mut occurrences = 0;
        for token in tokens {
            let hits = lower.matches(token.as_str()).count();
            if hits > 0 {
                distinct += 1;
                occurrences += hits;
            }
        }
        if distinct == 0 {
            continue;
        }
        let better = match best {
            None => true,
            Some((bd, bo, bi)) => {
                (distinct, occurrences) > (bd, bo)
                    || ((distinct, occurrences) == (bd, bo) && index < bi)
            }
        };
        if better {
            best = Some((distinct, occurrences, index));
            best_line = line;
        }
    }

    // No line matched any term: a title-only hit still deserves a result,
    // just without a body line.
    let chosen = if best_line.is_empty() {
        text.lines().next().unwrap_or("")
    } else {
        best_line
    };
    let trimmed = chosen.trim();
    let context = if trimmed.chars().count() > 160 {
        trimmed.chars().take(160).collect::<String>() + "…"
    } else {
        trimmed.to_string()
    };
    let line_number = best
        .map(|(_, _, index)| index)
        .map(|i| i as u32 + 1)
        .unwrap_or(1);
    Some((line_number, context))
}

/// Formats a bounded single-line snippet around `[match_start_byte..match_end_byte]`
/// and returns `(snippet, match_start_utf16, match_end_utf16)`.
fn format_line_snippet(
    line: &str,
    match_start_byte: usize,
    match_end_byte: usize,
) -> (String, u32, u32) {
    let trimmed_start = line.len() - line.trim_start().len();
    let trimmed_end = line.trim_end().len();
    let effective_start = trimmed_start.min(match_start_byte);
    let effective_end = trimmed_end.max(match_end_byte);
    let trimmed = &line[effective_start..effective_end];
    let rel_start = match_start_byte.saturating_sub(effective_start);
    let rel_end = match_end_byte.saturating_sub(effective_start);

    if trimmed.chars().count() <= MAX_LINE_SNIPPET_CHARS {
        let match_start = trimmed[..rel_start].encode_utf16().count() as u32;
        let match_end =
            match_start.saturating_add(trimmed[rel_start..rel_end].encode_utf16().count() as u32);
        return (trimmed.to_string(), match_start, match_end);
    }

    // Window around the match so long minified/prose lines remain bounded.
    let char_indices: Vec<(usize, char)> = trimmed.char_indices().collect();
    let start_char_idx = char_indices
        .partition_point(|&(byte_idx, _)| byte_idx < rel_start)
        .min(char_indices.len());
    let end_char_idx = char_indices
        .partition_point(|&(byte_idx, _)| byte_idx < rel_end)
        .min(char_indices.len());

    let context_before = 48usize;
    let win_start_char = start_char_idx.saturating_sub(context_before);
    let win_end_char = (win_start_char + MAX_LINE_SNIPPET_CHARS)
        .max(end_char_idx)
        .min(char_indices.len());
    let win_start_byte = char_indices
        .get(win_start_char)
        .map_or(trimmed.len(), |&(b, _)| b);
    let win_end_byte = char_indices
        .get(win_end_char)
        .map_or(trimmed.len(), |&(b, _)| b);

    let mut out = String::new();
    let mut prefix_utf16 = 0u32;
    if win_start_char > 0 {
        out.push('…');
        prefix_utf16 += 1;
    }
    let slice = &trimmed[win_start_byte..win_end_byte];
    out.push_str(slice);
    if win_end_char < char_indices.len() {
        out.push('…');
    }

    let clamped_start = rel_start.saturating_sub(win_start_byte).min(slice.len());
    let clamped_end = rel_end.saturating_sub(win_start_byte).min(slice.len());
    let match_start =
        prefix_utf16.saturating_add(slice[..clamped_start].encode_utf16().count() as u32);
    let match_end =
        match_start.saturating_add(slice[clamped_start..clamped_end].encode_utf16().count() as u32);
    (out, match_start, match_end)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::note::Note;

    fn sample_notes() -> Vec<Note> {
        vec![
            Note::parse(
                "architecture/search.md",
                "# Search\n#docs\nquery VaultIndex here\nvaultindex lowercase\nVaultIndexManager word\n😀 VaultIndex emoji\n",
            ),
            Note::parse(
                "architecture/indexing.md",
                "# Indexing\n#core\nbuild VaultIndex\nflush VaultIndex\n",
            ),
            Note::parse(
                "guides/intro.md",
                "# Intro\n#docs/public\nVaultIndex overview\n",
            ),
        ]
    }

    #[test]
    fn structured_search_supports_case_whole_word_and_multiple_matches_per_file() {
        let notes: Vec<Arc<Note>> = sample_notes().into_iter().map(Arc::new).collect();
        let index = SearchIndex::default();

        let response = index.query_structured(
            &VaultSearchQuery {
                query: "VaultIndex".to_string(),
                case_sensitive: true,
                whole_word: true,
                ..VaultSearchQuery::default()
            },
            &notes,
        );

        assert!(response.error.is_none());
        assert!(!response.truncated);
        assert_eq!(response.files.len(), 3);
        assert_eq!(response.total_matches, 5);

        let search_md = &response.files[1];
        assert_eq!(search_md.path, "architecture/search.md");
        assert_eq!(search_md.matches.len(), 2);
        assert_eq!(search_md.matches[0].line, 3);
        assert_eq!(search_md.matches[1].line, 6);

        // Verify exact UTF-16 offset after surrogate-pair emoji `😀` (2 UTF-16 units).
        let expected_offset =
            "# Search\n#docs\nquery VaultIndex here\nvaultindex lowercase\nVaultIndexManager word\n😀 "
                .encode_utf16()
                .count() as u32;
        assert_eq!(search_md.matches[1].offset, expected_offset);
        assert_eq!(
            search_md.matches[1].length,
            "VaultIndex".encode_utf16().count() as u32
        );
    }

    #[test]
    fn structured_search_filters_by_path_prefix_and_tag() {
        let notes: Vec<Arc<Note>> = sample_notes().into_iter().map(Arc::new).collect();
        let index = SearchIndex::default();

        let by_path = index.query_structured(
            &VaultSearchQuery {
                query: "VaultIndex".to_string(),
                path_prefix: Some("architecture/".to_string()),
                ..VaultSearchQuery::default()
            },
            &notes,
        );
        assert_eq!(by_path.files.len(), 2);

        let by_tag = index.query_structured(
            &VaultSearchQuery {
                query: "VaultIndex".to_string(),
                tag: Some("#docs".to_string()),
                ..VaultSearchQuery::default()
            },
            &notes,
        );
        // Matches both `#docs` and hierarchical `#docs/public`.
        assert_eq!(by_tag.files.len(), 2);
        assert_eq!(by_tag.files[0].path, "architecture/search.md");
        assert_eq!(by_tag.files[1].path, "guides/intro.md");
    }

    #[test]
    fn structured_search_handles_regex_replacement_preview_and_invalid_syntax() {
        let notes: Vec<Arc<Note>> = sample_notes().into_iter().map(Arc::new).collect();
        let index = SearchIndex::default();

        let regex_resp = index.query_structured(
            &VaultSearchQuery {
                query: r"(Vault)(Index)".to_string(),
                regex: true,
                case_sensitive: true,
                replace_with: Some("Workspace$2".to_string()),
                path_prefix: Some("guides/".to_string()),
                ..VaultSearchQuery::default()
            },
            &notes,
        );
        assert!(regex_resp.error.is_none());
        assert_eq!(regex_resp.total_matches, 1);
        assert_eq!(
            regex_resp.files[0].matches[0].replacement.as_deref(),
            Some("WorkspaceIndex")
        );

        let invalid = index.query_structured(
            &VaultSearchQuery {
                query: "(unclosed".to_string(),
                regex: true,
                ..VaultSearchQuery::default()
            },
            &notes,
        );
        assert!(invalid.error.is_some());
        assert!(invalid.files.is_empty());
        assert_eq!(invalid.total_matches, 0);
    }

    #[test]
    fn structured_search_respects_limit_and_sets_truncated() {
        let notes: Vec<Arc<Note>> = sample_notes().into_iter().map(Arc::new).collect();
        let index = SearchIndex::default();

        let limited = index.query_structured(
            &VaultSearchQuery {
                query: "VaultIndex".to_string(),
                limit: Some(2),
                ..VaultSearchQuery::default()
            },
            &notes,
        );
        assert_eq!(limited.total_matches, 2);
        assert!(limited.truncated);
    }
}
