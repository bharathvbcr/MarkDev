//! The vault: notes, the link graph between them, tags, and search.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use serde::{Deserialize, Serialize};

use super::ignore::{IgnoreEngine, IgnoreOptions};

use super::note::{
    has_url_scheme, percent_decode_once, strip_markdown_extension, Note, NoteLinkKind, WikiLink,
};
use super::search::{note_tokens, SearchIndex};

/// Stable slot identifier for a note inside a [`VaultSnapshot`].
///
/// Unlike a dense `Vec` index, a `NoteId` never shifts when other notes are
/// inserted or removed, so postings and backlinks stay valid under incremental
/// updates without renumbering the vault.
pub(crate) type NoteId = u32;

/// A link pointing at a note, with the line it came from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Backlink {
    /// Vault-relative path of the note containing the link.
    pub path: String,
    pub title: String,
    /// The line as written, for context in the panel.
    pub context: String,
    pub line: u32,
    /// Where in the source note the link sits, for jump-to-source.
    pub offset: u32,
}

/// A note that names this one without linking to it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnlinkedMention {
    pub path: String,
    pub title: String,
    pub context: String,
    pub line: u32,
    /// UTF-16 offset of the mention in its note, so it can be turned into a
    /// link — and jumped to, since the editor indexes by UTF-16.
    pub offset: u32,
}

/// A search hit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchHit {
    pub path: String,
    pub title: String,
    pub context: String,
    pub line: u32,
    pub score: u32,
}

/// A tag and how many notes carry it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TagCount {
    pub tag: String,
    pub count: u32,
}

/// Largest note the index will hold in memory by default (16 MiB).
pub const DEFAULT_MAX_NOTE_BYTES: usize = 16 * 1_048_576;

/// Largest aggregate body-text payload retained by an initial vault scan
/// (256 MiB). Parsed metadata adds overhead, so this deliberately bounds the
/// raw input well below a process-sized allocation.
pub const DEFAULT_MAX_VAULT_BYTES: usize = 256 * 1_048_576;

/// Accepts only a non-empty lexical path made entirely of normal relative
/// components. Filesystem mutation and in-memory mutation share this owner so
/// a caller cannot insert a path the rename boundary would later refuse.
pub fn validated_relative_path(value: &str) -> Option<&Path> {
    if value.is_empty() || value.contains('\0') {
        return None;
    }
    if value
        .split(['/', '\\'])
        .any(|component| component.is_empty() || component == "." || component == "..")
    {
        return None;
    }
    let path = Path::new(value);
    if path.is_absolute() {
        return None;
    }
    let mut components = path.components();
    let first = components.next()?;
    if !matches!(first, Component::Normal(_))
        || components.any(|component| !matches!(component, Component::Normal(_)))
    {
        return None;
    }
    Some(path)
}

/// Resource bounds for a recursive vault scan.
///
/// The Swift catch-up walker uses the same defaults. Keeping both limits
/// explicit prevents a corrupt or adversarial tree from turning vault open
/// into unbounded recursion or memory growth.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VaultScanLimits {
    /// The root is depth zero. Files directly inside a directory at this
    /// depth are still considered; child directories are not descended into.
    pub max_depth: usize,
    /// Every visible or ignored directory entry examined consumes one unit.
    pub max_entries: usize,
    /// Maximum bytes read from any one note.
    pub max_note_bytes: usize,
    /// Maximum aggregate note bytes read and retained by the scan.
    pub max_total_bytes: usize,
}

impl Default for VaultScanLimits {
    fn default() -> Self {
        Self {
            max_depth: 48,
            max_entries: 100_000,
            max_note_bytes: DEFAULT_MAX_NOTE_BYTES,
            max_total_bytes: DEFAULT_MAX_VAULT_BYTES,
        }
    }
}

/// A top-level directory that consumed scan budget or had skipped items.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SkippedDirectoryStat {
    pub path: String,
    pub count: usize,
}

/// What the initial filesystem scan was actually able to cover.
///
/// Not `Copy` (it carries [`SkippedDirectoryStat`]s), and non-exhaustive so
/// coverage fields can be added without breaking callers outside this crate.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct VaultScanStatus {
    pub scan_performed: bool,
    pub visited_entries: usize,
    /// In-policy Markdown candidates encountered during the bounded walk.
    pub discovered_files: usize,
    /// Metadata-snapshot bytes for every discovered candidate.
    pub discovered_bytes: u64,
    /// Candidates admitted by the per-note and aggregate byte budgets.
    pub selected_files: usize,
    /// Metadata-snapshot bytes for selected candidates.
    pub selected_bytes: u64,
    /// Selected files successfully read as bounded UTF-8 and parsed.
    pub indexed_files: usize,
    /// Actual UTF-8 bytes retained in indexed notes.
    pub indexed_bytes: u64,
    /// Discovered files not indexed for any reason. This aggregate prevents a
    /// caller from mistaking a byte-capped sample for a complete inventory.
    pub skipped_files: usize,
    pub skipped_symlinks: usize,
    pub unreadable_directories: usize,
    pub unreadable_entries: usize,
    pub unreadable_files: usize,
    pub oversized_files: usize,
    pub hit_depth_limit: bool,
    pub hit_entry_limit: bool,
    pub hit_total_byte_limit: bool,
    /// Top directories that consumed the scan budget when the scan stopped
    /// incomplete, ordered by descending count then ascending path.
    #[serde(default)]
    pub top_skipped_directories: Vec<SkippedDirectoryStat>,
}

impl VaultScanStatus {
    /// `true` only when the entire in-policy tree was inspected and read.
    pub fn is_complete(&self) -> bool {
        self.scan_performed
            && !self.hit_depth_limit
            && !self.hit_entry_limit
            && !self.hit_total_byte_limit
            && self.skipped_files == 0
            && self.unreadable_directories == 0
            && self.unreadable_entries == 0
            && self.unreadable_files == 0
            && self.oversized_files == 0
    }
}

/// A link a note points *out* at, with where it lands.
///
/// The mirror of [`Backlink`], and it carries the resolution rather than
/// leaving the caller to ask again: "which notes is this one connected to"
/// is one question, and answering it in two calls invites a caller to pair
/// a link with a resolution made against a different index state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OutgoingLink {
    /// The target as written, without the `#anchor` or `|alias`.
    pub target: String,
    /// Heading anchor, when the link was `[[Note#Heading]]`.
    pub anchor: Option<String>,
    /// What the reader sees — the alias when there is one.
    pub display: String,
    pub line: u32,
    /// UTF-16 offset of the link in this note.
    pub offset: u32,
    /// Vault-relative path of the note it resolves to, or `None` when the
    /// link is broken. A broken link is reported rather than dropped: a note
    /// linking at something that does not exist yet is ordinary in a vault,
    /// and a caller that wants only the live ones can filter.
    pub path: Option<String>,
}

/// A resolved link destination.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Resolution {
    pub path: String,
    /// UTF-16 offset of the anchored heading, when the link had one.
    pub offset: Option<u32>,
}

type BacklinkList = Arc<Vec<(NoteId, usize)>>;
type BacklinkMap = Arc<HashMap<NoteId, BacklinkList>>;

/// An immutable, structurally-shared point-in-time snapshot of an indexed vault.
///
/// Readers clone an `Arc<VaultSnapshot>` and run queries (`search`, `resolve`,
/// `backlinks`, `links`, `unlinked_mentions`, `graph`, etc.) concurrently
/// without holding any write lock. Unchanged notes (`Arc<Note>`), unchanged
/// posting buckets, and unchanged posting/backlink lists are shared across
/// consecutive snapshots via copy-on-write (`Arc::make_mut`).
#[derive(Debug, Clone)]
pub struct VaultSnapshot {
    pub(crate) root: Arc<PathBuf>,
    revision: u64,
    scan_status: VaultScanStatus,
    /// Notes in canonical vault-relative path order.
    sorted_notes: Arc<Vec<Arc<Note>>>,
    /// Notes indexed by stable `NoteId`.
    pub(crate) notes_by_id: Arc<Vec<Option<Arc<Note>>>>,
    /// Vault-relative path to stable `NoteId`.
    pub(crate) by_path: Arc<BTreeMap<Arc<str>, NoteId>>,
    /// Lowercased name (stem, title, alias, or extensionless path) to `NoteId`s.
    by_name: Arc<HashMap<Arc<str>, Arc<Vec<NoteId>>>>,
    /// Target `NoteId` to incoming `(source_id, link_index)` sorted in vault order.
    backlinks: BacklinkMap,
    search: SearchIndex,
}

impl Default for VaultSnapshot {
    fn default() -> Self {
        Self {
            root: Arc::new(PathBuf::new()),
            revision: 0,
            scan_status: VaultScanStatus::default(),
            sorted_notes: Arc::new(Vec::new()),
            notes_by_id: Arc::new(Vec::new()),
            by_path: Arc::new(BTreeMap::new()),
            by_name: Arc::new(HashMap::new()),
            backlinks: Arc::new(HashMap::new()),
            search: SearchIndex::default(),
        }
    }
}

impl VaultSnapshot {
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// Monotonic revision bumped whenever a mutation changes indexed content.
    pub fn revision(&self) -> u64 {
        self.revision
    }

    pub fn notes(&self) -> &[Arc<Note>] {
        &self.sorted_notes
    }

    pub fn note_count(&self) -> usize {
        self.sorted_notes.len()
    }

    pub fn scan_status(&self) -> VaultScanStatus {
        self.scan_status.clone()
    }

    pub fn note(&self, path: &str) -> Option<&Note> {
        let &id = self.by_path.get(path)?;
        self.note_by_id(id)
    }

    /// Number of search posting buckets structurally shared (`Arc::ptr_eq`)
    /// with `other`.
    pub fn shared_search_buckets(&self, other: &VaultSnapshot) -> usize {
        self.search.shared_bucket_count(&other.search)
    }

    /// Exposes the underlying `Arc<Note>` for structural-sharing assertions.
    pub fn note_arc(&self, path: &str) -> Option<&Arc<Note>> {
        let &id = self.by_path.get(path)?;
        self.notes_by_id.get(id as usize)?.as_ref()
    }

    /// Exposes the search index for structural-sharing assertions.
    pub fn search_index(&self) -> &SearchIndex {
        &self.search
    }

    pub(crate) fn note_by_id(&self, id: NoteId) -> Option<&Note> {
        self.notes_by_id.get(id as usize)?.as_deref()
    }

    /// Every note path in canonical vault order.
    pub fn note_paths(&self) -> Vec<&str> {
        self.sorted_notes
            .iter()
            .map(|note| note.path.as_str())
            .collect()
    }

    /// Stable `NoteId` of the note a wiki / name target names.
    ///
    /// Ambiguity resolves to the shallowest path, then alphabetically — the
    /// same rule Obsidian uses, so a vault moved between the two behaves the
    /// same way. Returning "the first match found" instead would make link
    /// resolution depend on directory iteration order.
    pub(crate) fn lookup(&self, target: &str) -> Option<NoteId> {
        let key = target.trim().trim_start_matches("./").to_lowercase();
        if key.is_empty() {
            return None;
        }
        let candidates = self
            .by_name
            .get(key.as_str())
            .or_else(|| self.by_name.get(format!("{key}.md").as_str()))?;

        candidates.iter().copied().min_by_key(|&id| {
            let path = self.note_by_id(id).map_or("", |note| note.path.as_str());
            (path.matches('/').count(), path)
        })
    }

    /// Source-relative resolution for a Markdown note destination.
    ///
    /// No global stem fallback: `[x](CONTRIBUTING.md)` from `docs/` does not
    /// open root `CONTRIBUTING.md` when the sibling is missing.
    pub(crate) fn lookup_from(&self, from_path: &str, target: &str) -> Option<NoteId> {
        let key = normalize_markdown_target(from_path, target)?;
        // `by_name` holds the path-without-extension spelling registered at
        // index time, which is exactly this key for a vault-relative path.
        let candidates = self.by_name.get(key.as_str())?;
        if key.contains('/') {
            // A path-shaped key must name that path, not a same-stem note
            // elsewhere that also answered to a shorter name.
            candidates.iter().copied().find(|&id| {
                self.note_by_id(id).is_some_and(|note| {
                    strip_markdown_extension(&note.path).eq_ignore_ascii_case(&key)
                })
            })
        } else {
            candidates.iter().copied().min_by_key(|&id| {
                let path = self.note_by_id(id).map_or("", |note| note.path.as_str());
                (path.matches('/').count(), path)
            })
        }
    }

    /// Resolves one indexed link under the rules for its kind.
    pub(crate) fn resolve_link_index(&self, source_path: &str, link: &WikiLink) -> Option<NoteId> {
        match link.kind {
            NoteLinkKind::Wiki => self.lookup(&link.target),
            NoteLinkKind::Markdown => self.lookup_from(source_path, &link.target),
        }
    }

    /// Resolves a link the same way backlinks, the graph, and `links()` do.
    pub fn resolve_link(&self, source_path: &str, link: &WikiLink) -> Option<Resolution> {
        let id = self.resolve_link_index(source_path, link)?;
        self.resolution_at(id, link.anchor.as_deref())
    }

    /// Resolves a `[[wikilink]]` target, with its heading anchor if any.
    pub fn resolve(&self, target: &str, anchor: Option<&str>) -> Option<Resolution> {
        let id = self.lookup(target)?;
        self.resolution_at(id, anchor)
    }

    /// Resolves a Markdown destination relative to `from_path`.
    pub fn resolve_from(
        &self,
        from_path: &str,
        target: &str,
        anchor: Option<&str>,
    ) -> Option<Resolution> {
        let id = self.lookup_from(from_path, target)?;
        self.resolution_at(id, anchor)
    }

    fn resolution_at(&self, id: NoteId, anchor: Option<&str>) -> Option<Resolution> {
        let note = self.note_by_id(id)?;
        let offset = anchor.and_then(|anchor| {
            let anchor = anchor.trim();
            // `[[Note#^block-id]]` names a block, not a heading.
            if let Some(block_id) = anchor.strip_prefix('^') {
                return block_offset(&note.text, block_id);
            }
            // Exact text first, then Obsidian's nested `Heading#Subheading`
            // path and punctuation-insensitive spelling.
            if let Some(heading) = note
                .headings
                .iter()
                .find(|heading| heading.text.eq_ignore_ascii_case(anchor))
            {
                return Some(heading.offset);
            }
            let outline: Vec<(u8, &str)> = note
                .headings
                .iter()
                .map(|heading| (heading.level, heading.text.as_str()))
                .collect();
            markdev_md::obsidian::heading_path_index(&outline, anchor)
                .map(|index| note.headings[index].offset)
        });
        Some(Resolution {
            path: note.path.clone(),
            offset,
        })
    }

    /// The links `path` points out at, in the order they appear in the note.
    pub fn links(&self, path: &str) -> Vec<OutgoingLink> {
        let Some(&id) = self.by_path.get(path) else {
            return Vec::new();
        };
        let Some(source) = self.note_by_id(id) else {
            return Vec::new();
        };
        source
            .links
            .iter()
            .map(|link| OutgoingLink {
                target: link.target.clone(),
                anchor: link.anchor.clone(),
                display: link.display.clone(),
                line: link.line,
                offset: link.offset,
                path: self
                    .resolve_link_index(&source.path, link)
                    .and_then(|target_id| self.note_by_id(target_id))
                    .map(|target| target.path.clone()),
            })
            .collect()
    }

    /// Links pointing at `path`, in canonical vault order.
    pub fn backlinks(&self, path: &str) -> Vec<Backlink> {
        let Some(&target) = self.by_path.get(path) else {
            return Vec::new();
        };
        let Some(sources) = self.backlinks.get(&target) else {
            return Vec::new();
        };

        sources
            .iter()
            .filter_map(|&(source_id, link_index)| {
                let source = self.note_by_id(source_id)?;
                let link = source.links.get(link_index)?;
                Some(Backlink {
                    path: source.path.clone(),
                    title: source.title.clone(),
                    context: line_text(&source.text, link.line),
                    line: link.line,
                    offset: link.offset,
                })
            })
            .collect()
    }

    /// Notes that mention this note's name in prose without linking to it.
    ///
    /// Pre-filtered via the snapshot's search postings so only notes containing
    /// the name's tokens pay the Unicode whole-word scan, while preserving
    /// exact whole-word Unicode offsets and canonical vault ordering.
    pub fn unlinked_mentions(&self, path: &str) -> Vec<UnlinkedMention> {
        let Some(&target) = self.by_path.get(path) else {
            return Vec::new();
        };
        let Some(target_note) = self.note_by_id(target) else {
            return Vec::new();
        };

        let linked: HashSet<NoteId> = self
            .backlinks
            .get(&target)
            .map(|sources| sources.iter().map(|&(id, _)| id).collect())
            .unwrap_or_default();

        let names = target_note.names();
        if names.is_empty() {
            return Vec::new();
        }

        // Gather union of posting-prefiltered candidates across all names.
        // If any name cannot be safely pre-filtered (e.g. CJK-only,
        // punctuation-only, or combining-mark edge cases), fall back to
        // scanning all unlinked notes so zero valid mentions are ever missed.
        let mut candidate_set: Option<HashSet<NoteId>> = Some(HashSet::new());
        for name in &names {
            match self.search.mention_candidates(name) {
                Some(ids) => {
                    if let Some(set) = candidate_set.as_mut() {
                        set.extend(ids);
                    }
                }
                None => {
                    candidate_set = None;
                    break;
                }
            }
        }

        let mut mentions = Vec::new();
        let mut check_note = |id: NoteId, note: &Note| {
            if id == target || linked.contains(&id) {
                return;
            }
            for name in &names {
                if let Some(offset) = find_whole_word(&note.text, name) {
                    let line = line_number(&note.text, offset);
                    mentions.push(UnlinkedMention {
                        path: note.path.clone(),
                        title: note.title.clone(),
                        context: line_text(&note.text, line),
                        line,
                        // The editor consumes UTF-16; the search runs in bytes.
                        offset: super::note::utf16_offset(&note.text, offset),
                    });
                    break;
                }
            }
        };

        match candidate_set {
            Some(candidates) => {
                // Sort candidates by vault-relative path to preserve exact
                // vault order regardless of NoteId allocation order.
                let mut ordered: Vec<(NoteId, &Note)> = candidates
                    .into_iter()
                    .filter(|&id| id != target && !linked.contains(&id))
                    .filter_map(|id| self.note_by_id(id).map(|note| (id, note)))
                    .collect();
                ordered.sort_by(|a, b| a.1.path.cmp(&b.1.path));
                for (id, note) in ordered {
                    check_note(id, note);
                }
            }
            None => {
                for note in self.sorted_notes.iter() {
                    if let Some(&id) = self.by_path.get(note.path.as_str()) {
                        check_note(id, note);
                    }
                }
            }
        }

        mentions
    }

    /// Full-text search across the vault.
    pub fn search(&self, query: &str, limit: usize) -> Vec<SearchHit> {
        self.search.query(query, &self.notes_by_id, limit)
    }

    /// Structured full-text search returning file-grouped matches with UTF-16 offsets.
    pub fn search_structured(
        &self,
        query: &super::search::VaultSearchQuery,
    ) -> super::search::VaultSearchResponse {
        self.search.query_structured(query, &self.sorted_notes)
    }

    /// Every tag with the number of notes carrying it, most used first.
    pub fn tags(&self) -> Vec<TagCount> {
        let mut counts: BTreeMap<&str, u32> = BTreeMap::new();
        for note in self.sorted_notes.iter() {
            for tag in &note.tags {
                *counts.entry(tag.as_str()).or_default() += 1;
            }
        }
        let mut tags: Vec<TagCount> = counts
            .into_iter()
            .map(|(tag, count)| TagCount {
                tag: tag.to_string(),
                count,
            })
            .collect();
        tags.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.tag.cmp(&b.tag)));
        tags
    }

    /// Notes carrying `tag`.
    pub fn notes_with_tag(&self, tag: &str) -> Vec<String> {
        self.sorted_notes
            .iter()
            .filter(|note| note.tags.iter().any(|existing| existing == tag))
            .map(|note| note.path.clone())
            .collect()
    }

    /// Link targets that resolve to nothing, so broken links can be surfaced.
    pub fn broken_links(&self) -> Vec<(String, String)> {
        let mut broken = Vec::new();
        for note in self.sorted_notes.iter() {
            for link in &note.links {
                if self.resolve_link_index(&note.path, link).is_none() {
                    broken.push((note.path.clone(), link.target.clone()));
                }
            }
        }
        broken
    }
}

/// An indexed vault with incremental updates and immutable snapshot publication.
#[derive(Debug, Default)]
pub struct Vault {
    /// Current published snapshot; cloned via `Arc::clone` for readers and
    /// mutated copy-on-write via `Arc::make_mut` on updates.
    pub(crate) snapshot: Arc<VaultSnapshot>,
    /// Recycled `NoteId`s from removed notes.
    free_ids: Vec<NoteId>,
    /// Cached sorted tokens per `NoteId` for incremental `SearchIndex` diffing.
    note_tokens: Vec<Option<Arc<[Arc<str>]>>>,
    /// Cached lowercased name keys per `NoteId` for incremental `by_name` diffing.
    note_names: Vec<Option<Vec<Arc<str>>>>,
    /// Cached normalized outgoing link target keys per `NoteId`.
    note_link_keys: Vec<Option<Vec<Arc<str>>>>,
    /// Reverse index: normalized link target key -> source `NoteId`s containing
    /// a link with that key. Used when `by_name` changes to re-resolve only
    /// affected notes rather than scanning the entire vault.
    links_by_target_key: HashMap<Arc<str>, Vec<NoteId>>,
    /// Distinct target `NoteId`s that each source `NoteId` currently contributes
    /// backlinks to.
    outgoing_targets: Vec<Vec<NoteId>>,
}

impl Vault {
    /// Reads Markdown under `root` with the standard safety bounds.
    /// Inspect [`Vault::scan_status`] before treating the inventory as complete.
    pub fn open(root: impl AsRef<Path>) -> Vault {
        Self::open_with_limits(root, VaultScanLimits::default())
    }

    /// Reads Markdown under `root` while enforcing caller-selected bounds.
    ///
    /// Symlinks are never followed. The canonical root is the containment
    /// boundary, and every directory and file is checked against it again
    /// before it is read. See [`Vault::scan_status`] before treating absence
    /// from the returned index as proof that a path is absent from disk.
    pub fn open_with_limits(root: impl AsRef<Path>, limits: VaultScanLimits) -> Vault {
        Self::open_with_options(root, limits, IgnoreOptions::default())
    }

    /// [`Vault::open_with_limits`], choosing which ignore files the walk
    /// honours. `.gitignore` and `.git/info/exclude` are read only when
    /// `ignore` opts in; see [`IgnoreOptions`].
    pub fn open_with_options(
        root: impl AsRef<Path>,
        limits: VaultScanLimits,
        ignore: IgnoreOptions,
    ) -> Vault {
        let requested_root = root.as_ref().to_path_buf();
        let Ok(root) = std::fs::canonicalize(&requested_root) else {
            let mut vault = Vault::build(requested_root, Vec::new());
            Arc::make_mut(&mut vault.snapshot).scan_status = VaultScanStatus {
                scan_performed: true,
                unreadable_directories: 1,
                ..VaultScanStatus::default()
            };
            return vault;
        };

        let (notes, scan_status) = collect(&root, limits, ignore);
        let mut vault = Vault::build(root, notes);
        Arc::make_mut(&mut vault.snapshot).scan_status = scan_status;
        vault
    }

    /// Builds a vault from notes already in memory. Used by tests, and by
    /// callers that have the text but not the files.
    pub fn build(root: PathBuf, mut notes: Vec<Note>) -> Vault {
        notes.sort_by(|a, b| a.path.cmp(&b.path));
        // If duplicate paths were passed, keep the last occurrence so `by_path`
        // and `sorted_notes` remain 1-to-1.
        let mut deduped: Vec<Note> = Vec::with_capacity(notes.len());
        for note in notes {
            if deduped.last().is_some_and(|prev| prev.path == note.path) {
                *deduped.last_mut().unwrap() = note;
            } else {
                deduped.push(note);
            }
        }

        let count = deduped.len();
        let sorted_notes: Vec<Arc<Note>> = deduped.into_iter().map(Arc::new).collect();
        let mut notes_by_id: Vec<Option<Arc<Note>>> = Vec::with_capacity(count);
        let mut by_path: BTreeMap<Arc<str>, NoteId> = BTreeMap::new();
        let mut raw_by_name: HashMap<Arc<str>, Vec<NoteId>> = HashMap::new();
        let mut note_names: Vec<Option<Vec<Arc<str>>>> = Vec::with_capacity(count);
        let mut note_link_keys: Vec<Option<Vec<Arc<str>>>> = Vec::with_capacity(count);
        let mut links_by_target_key: HashMap<Arc<str>, Vec<NoteId>> = HashMap::new();

        for (index, note) in sorted_notes.iter().enumerate() {
            let id = index as NoteId;
            notes_by_id.push(Some(Arc::clone(note)));
            by_path.insert(Arc::from(note.path.as_str()), id);

            let names = note_name_keys(note);
            for key in &names {
                raw_by_name.entry(Arc::clone(key)).or_default().push(id);
            }
            note_names.push(Some(names));

            let link_keys = link_target_keys(&note.path, &note.links);
            for key in &link_keys {
                links_by_target_key
                    .entry(Arc::clone(key))
                    .or_default()
                    .push(id);
            }
            note_link_keys.push(Some(link_keys));
        }

        for targets in raw_by_name.values_mut() {
            targets.sort_unstable();
            targets.dedup();
        }
        for linkers in links_by_target_key.values_mut() {
            linkers.sort_unstable();
            linkers.dedup();
        }

        let by_name: HashMap<Arc<str>, Arc<Vec<NoteId>>> = raw_by_name
            .into_iter()
            .map(|(k, v)| (k, Arc::new(v)))
            .collect();

        let (search, indexed_tokens) = SearchIndex::build_indexed(
            sorted_notes
                .iter()
                .enumerate()
                .map(|(i, n)| (i as NoteId, n.as_ref())),
        );
        let mut note_tokens_vec: Vec<Option<Arc<[Arc<str>]>>> = vec![None; count];
        for (id, tokens) in indexed_tokens {
            note_tokens_vec[id as usize] = Some(tokens);
        }

        let mut snapshot = VaultSnapshot {
            root: Arc::new(root),
            revision: 0,
            scan_status: VaultScanStatus::default(),
            sorted_notes: Arc::new(sorted_notes),
            notes_by_id: Arc::new(notes_by_id),
            by_path: Arc::new(by_path),
            by_name: Arc::new(by_name),
            backlinks: Arc::new(HashMap::new()),
            search,
        };

        let mut raw_backlinks: HashMap<NoteId, Vec<(NoteId, usize)>> = HashMap::new();
        let mut outgoing_targets: Vec<Vec<NoteId>> = vec![Vec::new(); count];

        for (index, note) in snapshot.sorted_notes.iter().enumerate() {
            let source_id = index as NoteId;
            let mut targets_for_source: Vec<NoteId> = Vec::new();
            for (link_index, link) in note.links.iter().enumerate() {
                if let Some(target_id) = snapshot.resolve_link_index(&note.path, link) {
                    raw_backlinks
                        .entry(target_id)
                        .or_default()
                        .push((source_id, link_index));
                    targets_for_source.push(target_id);
                }
            }
            targets_for_source.sort_unstable();
            targets_for_source.dedup();
            outgoing_targets[index] = targets_for_source;
        }

        // `sorted_notes` is already in path order and `link_index` is ascending,
        // so each `raw_backlinks` list is already in canonical vault order.
        snapshot.backlinks = Arc::new(
            raw_backlinks
                .into_iter()
                .map(|(k, v)| (k, Arc::new(v)))
                .collect(),
        );

        Vault {
            snapshot: Arc::new(snapshot),
            free_ids: Vec::new(),
            note_tokens: note_tokens_vec,
            note_names,
            note_link_keys,
            links_by_target_key,
            outgoing_targets,
        }
    }

    /// Reconstructs a mutable `Vault` from an existing `VaultSnapshot`.
    pub fn from_snapshot(snapshot: &VaultSnapshot) -> Vault {
        let notes: Vec<Note> = snapshot
            .sorted_notes
            .iter()
            .map(|note| (**note).clone())
            .collect();
        let mut vault = Vault::build(snapshot.root().to_path_buf(), notes);
        let snap = Arc::make_mut(&mut vault.snapshot);
        snap.scan_status = snapshot.scan_status.clone();
        snap.revision = snapshot.revision;
        vault
    }

    /// Returns the latest immutable snapshot handle (O(1) `Arc::clone`).
    pub fn snapshot(&self) -> Arc<VaultSnapshot> {
        Arc::clone(&self.snapshot)
    }

    pub fn root(&self) -> &Path {
        self.snapshot.root()
    }

    pub fn notes(&self) -> &[Arc<Note>] {
        self.snapshot.notes()
    }

    /// Coverage of the filesystem walk that produced this index.
    pub fn scan_status(&self) -> VaultScanStatus {
        self.snapshot.scan_status()
    }

    pub fn note(&self, path: &str) -> Option<&Note> {
        self.snapshot.note(path)
    }

    /// Replaces one note's content and incrementally updates the derived indexes.
    pub fn update(&mut self, path: &str, source: &str) -> bool {
        if validated_relative_path(path).is_none() {
            return false;
        }
        if self
            .snapshot
            .note(path)
            .is_some_and(|existing| existing.text == source)
        {
            return false;
        }
        self.apply_batch(vec![(path.to_string(), source.to_string())], Vec::new()) > 0
    }

    /// Removes a note by vault-relative path, incrementally updating all indexes.
    pub fn remove(&mut self, path: &str) {
        if self.snapshot.by_path.contains_key(path) {
            self.apply_batch(Vec::new(), vec![path.to_string()]);
        }
    }

    /// Coalesces and applies a batch of note updates and removals in a single
    /// incremental snapshot publication.
    ///
    /// Returns the number of notes that actually changed (added, modified, or
    /// removed). When zero notes change, the snapshot and revision are left
    /// untouched.
    pub fn apply_batch(&mut self, updates: Vec<(String, String)>, removals: Vec<String>) -> usize {
        enum BatchOp {
            Update(String),
            Remove,
        }

        let mut coalesced: BTreeMap<String, BatchOp> = BTreeMap::new();
        for (path, text) in updates {
            if validated_relative_path(&path).is_some() {
                coalesced.insert(path, BatchOp::Update(text));
            }
        }
        for path in removals {
            if validated_relative_path(&path).is_some() {
                coalesced.insert(path, BatchOp::Remove);
            }
        }

        // Filter out no-ops before copying the snapshot struct.
        let mut effective_updates: Vec<(String, String)> = Vec::new();
        let mut effective_removals: Vec<String> = Vec::new();
        for (path, op) in coalesced {
            match op {
                BatchOp::Update(text) => {
                    if self
                        .snapshot
                        .note(&path)
                        .is_some_and(|existing| existing.text == text)
                    {
                        continue;
                    }
                    effective_updates.push((path, text));
                }
                BatchOp::Remove => {
                    if self.snapshot.by_path.contains_key(path.as_str()) {
                        effective_removals.push(path);
                    }
                }
            }
        }

        let changed_count = effective_updates.len() + effective_removals.len();
        if changed_count == 0 {
            return 0;
        }

        let snap = Arc::make_mut(&mut self.snapshot);
        let mut changed_name_keys: BTreeSet<Arc<str>> = BTreeSet::new();
        let mut sources_to_recompute: BTreeSet<NoteId> = BTreeSet::new();

        // Phase 1a: Removals.
        for path in effective_removals {
            let Some(id) = Arc::make_mut(&mut snap.by_path).remove(path.as_str()) else {
                continue;
            };
            let sorted = Arc::make_mut(&mut snap.sorted_notes);
            if let Ok(pos) = sorted.binary_search_by(|note| note.path.as_str().cmp(path.as_str())) {
                sorted.remove(pos);
            }

            // Clear outgoing backlinks contributed by this note.
            let old_targets = std::mem::take(&mut self.outgoing_targets[id as usize]);
            if !old_targets.is_empty() {
                let backlinks_map = Arc::make_mut(&mut snap.backlinks);
                for target_id in old_targets {
                    remove_source_from_backlinks(backlinks_map, target_id, id);
                }
            }
            // Drop any backlinks list keyed by this deleted note.
            if snap.backlinks.contains_key(&id) {
                Arc::make_mut(&mut snap.backlinks).remove(&id);
            }

            // Remove from reverse link-target index.
            if let Some(old_link_keys) = self.note_link_keys[id as usize].take() {
                for key in old_link_keys {
                    remove_id_from_vec_map(&mut self.links_by_target_key, &key, id);
                }
            }

            // Remove from `by_name` and mark those keys dirty so any linkers
            // targeting those names re-resolve.
            if let Some(old_names) = self.note_names[id as usize].take() {
                let by_name = Arc::make_mut(&mut snap.by_name);
                for key in old_names {
                    remove_id_from_arc_vec_map(by_name, &key, id);
                    changed_name_keys.insert(key);
                }
            }

            // Remove from `SearchIndex`.
            if let Some(old_tokens) = self.note_tokens[id as usize].take() {
                snap.search.remove_note(id, &old_tokens);
            }

            Arc::make_mut(&mut snap.notes_by_id)[id as usize] = None;
            self.free_ids.push(id);
        }

        // Phase 1b: Updates and additions.
        for (path, text) in effective_updates {
            let new_note = Arc::new(Note::parse(path.clone(), &text));
            let new_tokens = note_tokens(&new_note);
            let new_names = note_name_keys(&new_note);
            let new_link_keys = link_target_keys(&new_note.path, &new_note.links);

            if let Some(&id) = snap.by_path.get(path.as_str()) {
                let idx = id as usize;
                let links_changed = snap.notes_by_id[idx]
                    .as_ref()
                    .is_none_or(|old| old.links != new_note.links);

                Arc::make_mut(&mut snap.notes_by_id)[idx] = Some(Arc::clone(&new_note));
                let sorted = Arc::make_mut(&mut snap.sorted_notes);
                if let Ok(pos) =
                    sorted.binary_search_by(|note| note.path.as_str().cmp(path.as_str()))
                {
                    sorted[pos] = Arc::clone(&new_note);
                }

                // Diff names incrementally.
                let old_names = self.note_names[idx].take().unwrap_or_default();
                if old_names != new_names {
                    let by_name = Arc::make_mut(&mut snap.by_name);
                    diff_sorted_arc_keys(&old_names, &new_names, |diff| match diff {
                        KeyDiff::Removed(removed) => {
                            remove_id_from_arc_vec_map(by_name, removed, id);
                            changed_name_keys.insert(Arc::clone(removed));
                        }
                        KeyDiff::Added(added) => {
                            insert_id_into_arc_vec_map(by_name, Arc::clone(added), id);
                            changed_name_keys.insert(Arc::clone(added));
                        }
                    });
                }
                self.note_names[idx] = Some(new_names);

                // Diff reverse link-target keys incrementally.
                let old_link_keys = self.note_link_keys[idx].take().unwrap_or_default();
                if old_link_keys != new_link_keys {
                    diff_sorted_arc_keys(&old_link_keys, &new_link_keys, |diff| match diff {
                        KeyDiff::Removed(removed) => {
                            remove_id_from_vec_map(&mut self.links_by_target_key, removed, id);
                        }
                        KeyDiff::Added(added) => {
                            insert_id_into_vec_map(
                                &mut self.links_by_target_key,
                                Arc::clone(added),
                                id,
                            );
                        }
                    });
                }
                self.note_link_keys[idx] = Some(new_link_keys);

                // Diff search postings incrementally.
                let old_tokens = self.note_tokens[idx].take();
                snap.search
                    .update_note(id, old_tokens.as_deref().unwrap_or(&[]), &new_tokens);
                self.note_tokens[idx] = Some(new_tokens);

                if links_changed {
                    sources_to_recompute.insert(id);
                }
            } else {
                // New note: reuse a freed ID or allocate at the tail.
                let id = match self.free_ids.pop() {
                    Some(reused) => reused,
                    None => {
                        let next = snap.notes_by_id.len() as NoteId;
                        Arc::make_mut(&mut snap.notes_by_id).push(None);
                        self.note_tokens.push(None);
                        self.note_names.push(None);
                        self.note_link_keys.push(None);
                        self.outgoing_targets.push(Vec::new());
                        next
                    }
                };
                let idx = id as usize;

                Arc::make_mut(&mut snap.notes_by_id)[idx] = Some(Arc::clone(&new_note));
                Arc::make_mut(&mut snap.by_path).insert(Arc::from(path.as_str()), id);
                let sorted = Arc::make_mut(&mut snap.sorted_notes);
                let insert_pos = sorted
                    .binary_search_by(|note| note.path.as_str().cmp(path.as_str()))
                    .unwrap_or_else(|pos| pos);
                sorted.insert(insert_pos, Arc::clone(&new_note));

                let by_name = Arc::make_mut(&mut snap.by_name);
                for key in &new_names {
                    insert_id_into_arc_vec_map(by_name, Arc::clone(key), id);
                    changed_name_keys.insert(Arc::clone(key));
                }
                self.note_names[idx] = Some(new_names);

                for key in &new_link_keys {
                    insert_id_into_vec_map(&mut self.links_by_target_key, Arc::clone(key), id);
                }
                self.note_link_keys[idx] = Some(new_link_keys);

                snap.search.update_note(id, &[], &new_tokens);
                self.note_tokens[idx] = Some(new_tokens);

                sources_to_recompute.insert(id);
            }
        }

        // Phase 2: Re-resolve outgoing edges for notes whose links changed or
        // that link to a name whose candidate set changed.
        for key in &changed_name_keys {
            if let Some(linkers) = self.links_by_target_key.get(key) {
                sources_to_recompute.extend(linkers.iter().copied());
            }
        }

        if !sources_to_recompute.is_empty() {
            // Collect new resolved targets before taking mutable borrow of
            // `snap.backlinks`, since `resolve_link_index` reads `snap`.
            let mut resolved_edges: Vec<(NoteId, Vec<(NoteId, usize)>)> =
                Vec::with_capacity(sources_to_recompute.len());
            for &source_id in &sources_to_recompute {
                let mut edges = Vec::new();
                if let Some(source_note) = snap.note_by_id(source_id) {
                    for (link_index, link) in source_note.links.iter().enumerate() {
                        if let Some(target_id) = snap.resolve_link_index(&source_note.path, link) {
                            edges.push((target_id, link_index));
                        }
                    }
                }
                resolved_edges.push((source_id, edges));
            }

            let notes_by_id = Arc::clone(&snap.notes_by_id);
            let backlinks_map = Arc::make_mut(&mut snap.backlinks);
            let mut touched_targets: BTreeSet<NoteId> = BTreeSet::new();

            for (source_id, edges) in resolved_edges {
                let old_targets = std::mem::take(&mut self.outgoing_targets[source_id as usize]);
                for old_target in old_targets {
                    remove_source_from_backlinks(backlinks_map, old_target, source_id);
                }

                let mut new_targets: Vec<NoteId> = Vec::with_capacity(edges.len());
                for (target_id, link_index) in edges {
                    let entry = backlinks_map
                        .entry(target_id)
                        .or_insert_with(|| Arc::new(Vec::new()));
                    Arc::make_mut(entry).push((source_id, link_index));
                    touched_targets.insert(target_id);
                    new_targets.push(target_id);
                }
                new_targets.sort_unstable();
                new_targets.dedup();
                self.outgoing_targets[source_id as usize] = new_targets;
            }

            // Keep every modified target's backlinks sorted in canonical vault
            // order: `(source_note.path, link_index)`.
            for target_id in touched_targets {
                if let Some(entry) = backlinks_map.get_mut(&target_id) {
                    let list = Arc::make_mut(entry);
                    list.sort_by(|&(a_id, a_link), &(b_id, b_link)| {
                        let a_path = notes_by_id
                            .get(a_id as usize)
                            .and_then(|n| n.as_deref())
                            .map_or("", |n| n.path.as_str());
                        let b_path = notes_by_id
                            .get(b_id as usize)
                            .and_then(|n| n.as_deref())
                            .map_or("", |n| n.path.as_str());
                        a_path.cmp(b_path).then_with(|| a_link.cmp(&b_link))
                    });
                }
            }
        }

        snap.revision = snap.revision.saturating_add(1);
        changed_count
    }

    pub(crate) fn lookup(&self, target: &str) -> Option<NoteId> {
        self.snapshot.lookup(target)
    }

    pub(crate) fn lookup_from(&self, from_path: &str, target: &str) -> Option<NoteId> {
        self.snapshot.lookup_from(from_path, target)
    }

    /// Resolves a link the same way backlinks, the graph, and `links()` do.
    pub fn resolve_link(&self, source_path: &str, link: &WikiLink) -> Option<Resolution> {
        self.snapshot.resolve_link(source_path, link)
    }

    /// Resolves a `[[wikilink]]` target, with its heading anchor if any.
    pub fn resolve(&self, target: &str, anchor: Option<&str>) -> Option<Resolution> {
        self.snapshot.resolve(target, anchor)
    }

    /// Resolves a Markdown destination relative to `from_path`.
    pub fn resolve_from(
        &self,
        from_path: &str,
        target: &str,
        anchor: Option<&str>,
    ) -> Option<Resolution> {
        self.snapshot.resolve_from(from_path, target, anchor)
    }

    /// The links `path` points out at, in the order they appear in the note.
    pub fn links(&self, path: &str) -> Vec<OutgoingLink> {
        self.snapshot.links(path)
    }

    /// Links pointing at `path`, in canonical vault order.
    pub fn backlinks(&self, path: &str) -> Vec<Backlink> {
        self.snapshot.backlinks(path)
    }

    /// Notes that mention this note's name in prose without linking to it.
    pub fn unlinked_mentions(&self, path: &str) -> Vec<UnlinkedMention> {
        self.snapshot.unlinked_mentions(path)
    }

    /// Full-text search across the vault.
    pub fn search(&self, query: &str, limit: usize) -> Vec<SearchHit> {
        self.snapshot.search(query, limit)
    }

    /// Structured full-text search returning file-grouped matches with UTF-16 offsets.
    pub fn search_structured(
        &self,
        query: &super::search::VaultSearchQuery,
    ) -> super::search::VaultSearchResponse {
        self.snapshot.search_structured(query)
    }

    /// Every tag with the number of notes carrying it, most used first.
    pub fn tags(&self) -> Vec<TagCount> {
        self.snapshot.tags()
    }

    /// Notes carrying `tag`.
    pub fn notes_with_tag(&self, tag: &str) -> Vec<String> {
        self.snapshot.notes_with_tag(tag)
    }

    /// Link targets that resolve to nothing, so broken links can be surfaced.
    pub fn broken_links(&self) -> Vec<(String, String)> {
        self.snapshot.broken_links()
    }
}

/// Sorted, deduplicated lowercased names by which `note` can be targeted.
fn note_name_keys(note: &Note) -> Vec<Arc<str>> {
    let mut keys: Vec<Arc<str>> = note
        .names()
        .into_iter()
        .map(|name| Arc::from(name.to_lowercase()))
        .collect();
    let without_extension = strip_markdown_extension(&note.path).to_lowercase();
    keys.push(Arc::from(without_extension));
    keys.sort();
    keys.dedup();
    keys
}

/// Sorted, deduplicated normalized target keys consulted when resolving `links`.
fn link_target_keys(source_path: &str, links: &[WikiLink]) -> Vec<Arc<str>> {
    let mut keys: Vec<Arc<str>> = Vec::new();
    for link in links {
        match link.kind {
            NoteLinkKind::Wiki => {
                let key = link.target.trim().trim_start_matches("./").to_lowercase();
                if !key.is_empty() {
                    let with_md = format!("{key}.md");
                    keys.push(Arc::from(key));
                    keys.push(Arc::from(with_md));
                }
            }
            NoteLinkKind::Markdown => {
                if let Some(key) = normalize_markdown_target(source_path, &link.target) {
                    keys.push(Arc::from(key));
                }
            }
        }
    }
    keys.sort();
    keys.dedup();
    keys
}

enum KeyDiff<T> {
    Removed(T),
    Added(T),
}

fn diff_sorted_arc_keys(
    old: &[Arc<str>],
    new: &[Arc<str>],
    mut on_diff: impl FnMut(KeyDiff<&Arc<str>>),
) {
    let (mut i, mut j) = (0, 0);
    while i < old.len() && j < new.len() {
        match old[i].cmp(&new[j]) {
            std::cmp::Ordering::Equal => {
                i += 1;
                j += 1;
            }
            std::cmp::Ordering::Less => {
                on_diff(KeyDiff::Removed(&old[i]));
                i += 1;
            }
            std::cmp::Ordering::Greater => {
                on_diff(KeyDiff::Added(&new[j]));
                j += 1;
            }
        }
    }
    while i < old.len() {
        on_diff(KeyDiff::Removed(&old[i]));
        i += 1;
    }
    while j < new.len() {
        on_diff(KeyDiff::Added(&new[j]));
        j += 1;
    }
}

fn insert_id_into_vec_map(map: &mut HashMap<Arc<str>, Vec<NoteId>>, key: Arc<str>, id: NoteId) {
    let list = map.entry(key).or_default();
    if let Err(pos) = list.binary_search(&id) {
        list.insert(pos, id);
    }
}

fn remove_id_from_vec_map(map: &mut HashMap<Arc<str>, Vec<NoteId>>, key: &str, id: NoteId) {
    let remove_key = if let Some(list) = map.get_mut(key) {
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

fn insert_id_into_arc_vec_map(
    map: &mut HashMap<Arc<str>, Arc<Vec<NoteId>>>,
    key: Arc<str>,
    id: NoteId,
) {
    let entry = map
        .entry(key)
        .or_insert_with(|| Arc::new(Vec::with_capacity(1)));
    if entry.binary_search(&id).is_err() {
        let list = Arc::make_mut(entry);
        if let Err(pos) = list.binary_search(&id) {
            list.insert(pos, id);
        }
    }
}

fn remove_id_from_arc_vec_map(
    map: &mut HashMap<Arc<str>, Arc<Vec<NoteId>>>,
    key: &str,
    id: NoteId,
) {
    let remove_key = if let Some(entry) = map.get_mut(key) {
        if entry.binary_search(&id).is_ok() {
            let list = Arc::make_mut(entry);
            if let Ok(pos) = list.binary_search(&id) {
                list.remove(pos);
            }
            list.is_empty()
        } else {
            false
        }
    } else {
        false
    };
    if remove_key {
        map.remove(key);
    }
}

fn remove_source_from_backlinks(
    map: &mut HashMap<NoteId, Arc<Vec<(NoteId, usize)>>>,
    target_id: NoteId,
    source_id: NoteId,
) {
    let remove_key = if let Some(entry) = map.get_mut(&target_id) {
        if entry.iter().any(|&(src, _)| src == source_id) {
            let list = Arc::make_mut(entry);
            list.retain(|&(src, _)| src != source_id);
            list.is_empty()
        } else {
            false
        }
    } else {
        false
    };
    if remove_key {
        map.remove(&target_id);
    }
}

/// Maximum raw directory entries buffered from a single `read_dir` call so a
/// hostile directory with millions of entries cannot cause unbounded memory
/// allocation while sorting lexically.
const MAX_SINGLE_DIR_READ_ENTRIES: usize = 250_000;

/// Maximum entries retained in [`VaultScanStatus::top_skipped_directories`].
const MAX_TOP_SKIPPED_DIRECTORIES: usize = 5;

/// Walks the in-policy tree in lexically sorted breadth-first order without
/// following filesystem aliases.
fn collect(
    root: &Path,
    limits: VaultScanLimits,
    ignore_options: IgnoreOptions,
) -> (Vec<Note>, VaultScanStatus) {
    let mut notes = Vec::new();
    let mut status = VaultScanStatus {
        scan_performed: true,
        ..VaultScanStatus::default()
    };
    let mut ignore = IgnoreEngine::with_options(root, ignore_options);
    let mut pending: VecDeque<(PathBuf, String, usize)> = VecDeque::new();
    pending.push_back((root.to_path_buf(), String::new(), 0_usize));
    let mut top_dir_counts: HashMap<String, usize> = HashMap::new();

    'directories: while let Some((directory, rel_dir, depth)) = pending.pop_front() {
        // A directory may have been replaced with a symlink after its parent
        // was listed. Resolve it immediately before use and fail closed if it
        // no longer belongs to the canonical vault.
        let Ok(canonical_directory) = std::fs::canonicalize(&directory) else {
            status.unreadable_directories = status.unreadable_directories.saturating_add(1);
            continue;
        };
        let Ok(metadata) = std::fs::symlink_metadata(&directory) else {
            status.unreadable_directories = status.unreadable_directories.saturating_add(1);
            continue;
        };
        if metadata.file_type().is_symlink() || !canonical_directory.starts_with(root) {
            status.skipped_symlinks = status.skipped_symlinks.saturating_add(1);
            continue;
        }

        ignore.ensure_dir_loaded(&rel_dir);

        let Ok(entries_iter) = std::fs::read_dir(&directory) else {
            status.unreadable_directories = status.unreadable_directories.saturating_add(1);
            continue;
        };

        let mut dir_entries: Vec<(std::ffi::OsString, std::fs::DirEntry)> = Vec::new();
        let mut dir_read_errors = 0usize;
        for entry in entries_iter {
            if dir_entries.len().saturating_add(dir_read_errors) >= MAX_SINGLE_DIR_READ_ENTRIES {
                status.hit_entry_limit = true;
                break;
            }
            match entry {
                Ok(entry) => dir_entries.push((entry.file_name(), entry)),
                Err(_) => dir_read_errors = dir_read_errors.saturating_add(1),
            }
        }
        dir_entries.sort_by(|a, b| a.0.cmp(&b.0));

        let top_dir_for_parent: Option<&str> = if rel_dir.is_empty() {
            None
        } else {
            rel_dir.split('/').next()
        };

        for _ in 0..dir_read_errors {
            if status.visited_entries >= limits.max_entries {
                status.hit_entry_limit = true;
                break 'directories;
            }
            status.visited_entries = status.visited_entries.saturating_add(1);
            status.unreadable_entries = status.unreadable_entries.saturating_add(1);
        }

        for (raw_name, entry) in dir_entries {
            let path = entry.path();
            let name = raw_name.to_string_lossy().to_string();
            let Ok(file_type) = entry.file_type() else {
                if status.visited_entries >= limits.max_entries {
                    status.hit_entry_limit = true;
                    break 'directories;
                }
                status.visited_entries = status.visited_entries.saturating_add(1);
                status.unreadable_entries = status.unreadable_entries.saturating_add(1);
                continue;
            };

            // `DirEntry::file_type` and `symlink_metadata` do not follow the
            // link. Skipping every symlink is intentionally stricter than
            // following only links that currently resolve inside: it remains
            // safe if their target is changed between checks.
            if file_type.is_symlink() {
                status.skipped_symlinks = status.skipped_symlinks.saturating_add(1);
                continue;
            }

            if name.starts_with('.') {
                continue;
            }

            let entry_rel = if rel_dir.is_empty() {
                name.clone()
            } else {
                format!("{rel_dir}/{name}")
            };
            let is_dir = file_type.is_dir();

            // Evaluate `.markdevignore`, baseline, and (when opted in) Git's
            // ignore rules before counting or descending into any
            // directory so ignored trees never consume `max_entries`.
            if ignore.is_entry_ignored(&entry_rel, is_dir) {
                continue;
            }

            if status.visited_entries >= limits.max_entries {
                status.hit_entry_limit = true;
                break 'directories;
            }
            status.visited_entries = status.visited_entries.saturating_add(1);

            if let Some(top_dir) = top_dir_for_parent {
                let count = top_dir_counts.entry(top_dir.to_string()).or_default();
                *count = count.saturating_add(1);
            } else if is_dir {
                let count = top_dir_counts.entry(name.clone()).or_default();
                *count = count.saturating_add(1);
            }

            if is_dir {
                if depth >= limits.max_depth {
                    status.hit_depth_limit = true;
                } else {
                    pending.push_back((path, entry_rel, depth + 1));
                }
                continue;
            }

            if !file_type.is_file() || !is_markdown(&path) {
                continue;
            }

            status.discovered_files = status.discovered_files.saturating_add(1);

            // Repeat both checks immediately before reading. This catches an
            // entry swapped for a symlink or moved outside after `read_dir`.
            let Ok(metadata) = std::fs::symlink_metadata(&path) else {
                status.unreadable_files = status.unreadable_files.saturating_add(1);
                continue;
            };
            let Ok(canonical_path) = std::fs::canonicalize(&path) else {
                status.unreadable_files = status.unreadable_files.saturating_add(1);
                continue;
            };
            if metadata.file_type().is_symlink()
                || !metadata.file_type().is_file()
                || !canonical_path.starts_with(root)
            {
                status.skipped_symlinks = status
                    .skipped_symlinks
                    .saturating_add(usize::from(metadata.file_type().is_symlink()));
                continue;
            }

            let declared_bytes = metadata.len();
            status.discovered_bytes = status.discovered_bytes.saturating_add(declared_bytes);
            let note_limit = u64::try_from(limits.max_note_bytes).unwrap_or(u64::MAX);
            if declared_bytes > note_limit {
                status.oversized_files = status.oversized_files.saturating_add(1);
                continue;
            }
            let total_limit = u64::try_from(limits.max_total_bytes).unwrap_or(u64::MAX);
            let Some(proposed_selected_bytes) = status.selected_bytes.checked_add(declared_bytes)
            else {
                status.hit_total_byte_limit = true;
                continue;
            };
            if proposed_selected_bytes > total_limit {
                status.hit_total_byte_limit = true;
                continue;
            }
            status.selected_files = status.selected_files.saturating_add(1);
            status.selected_bytes = proposed_selected_bytes;

            let remaining_bytes = total_limit.saturating_sub(status.indexed_bytes);
            let text = match read_regular_file(
                &canonical_path,
                limits.max_note_bytes,
                usize::try_from(remaining_bytes).unwrap_or(usize::MAX),
            ) {
                Ok(ReadRegularFile::Text(text)) => text,
                Ok(ReadRegularFile::OversizedNote) => {
                    status.oversized_files = status.oversized_files.saturating_add(1);
                    continue;
                }
                Ok(ReadRegularFile::TotalBudgetExceeded) => {
                    status.hit_total_byte_limit = true;
                    continue;
                }
                Err(_) => {
                    status.unreadable_files = status.unreadable_files.saturating_add(1);
                    continue;
                }
            };
            let Ok(relative) = path.strip_prefix(root) else {
                status.unreadable_files = status.unreadable_files.saturating_add(1);
                continue;
            };
            status.indexed_files = status.indexed_files.saturating_add(1);
            status.indexed_bytes = status
                .indexed_bytes
                .saturating_add(u64::try_from(text.len()).unwrap_or(u64::MAX));
            notes.push(Note::parse(
                relative.to_string_lossy().replace('\\', "/"),
                &text,
            ));
        }
    }

    status.skipped_files = status.discovered_files.saturating_sub(status.indexed_files);
    if !status.is_complete() && !top_dir_counts.is_empty() {
        let mut ranked: Vec<SkippedDirectoryStat> = top_dir_counts
            .into_iter()
            .map(|(path, count)| SkippedDirectoryStat { path, count })
            .collect();
        ranked.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.path.cmp(&b.path)));
        ranked.truncate(MAX_TOP_SKIPPED_DIRECTORIES);
        status.top_skipped_directories = ranked;
    }

    (notes, status)
}

pub(crate) enum ReadRegularFile {
    Text(String),
    OversizedNote,
    TotalBudgetExceeded,
}

pub(crate) fn read_regular_file(
    path: &Path,
    maximum_note_bytes: usize,
    remaining_total_bytes: usize,
) -> io::Result<ReadRegularFile> {
    let mut options = std::fs::OpenOptions::new();
    options.read(true);
    // macOS provides the stronger O_NOFOLLOW_ANY: unlike O_NOFOLLOW, it
    // rejects a symlink swapped into any parent component during the scan.
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        const O_NOFOLLOW_ANY: i32 = 0x2000_0000;
        const O_NONBLOCK: i32 = 0x0004;
        options.custom_flags(O_NOFOLLOW_ANY | O_NONBLOCK);
    }
    let file = options.open(path)?;
    let metadata = file.metadata()?;
    if !metadata.file_type().is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "vault entry is no longer a regular file",
        ));
    }
    let note_limit = u64::try_from(maximum_note_bytes).unwrap_or(u64::MAX);
    if metadata.len() > note_limit {
        return Ok(ReadRegularFile::OversizedNote);
    }
    let total_limit = u64::try_from(remaining_total_bytes).unwrap_or(u64::MAX);
    if metadata.len() > total_limit {
        return Ok(ReadRegularFile::TotalBudgetExceeded);
    }

    // Metadata is only a snapshot: cap the read too, so a file growing after
    // `metadata()` cannot allocate beyond the contract.
    let maximum_read_bytes = maximum_note_bytes.min(remaining_total_bytes);
    let read_limit = u64::try_from(maximum_read_bytes)
        .unwrap_or(u64::MAX)
        .saturating_add(1);
    let allocation_limit = u64::try_from(maximum_read_bytes).unwrap_or(u64::MAX);
    let capacity = usize::try_from(metadata.len().min(allocation_limit)).unwrap_or(usize::MAX);
    let mut bytes = Vec::with_capacity(capacity);
    file.take(read_limit).read_to_end(&mut bytes)?;
    if bytes.len() > maximum_note_bytes {
        return Ok(ReadRegularFile::OversizedNote);
    }
    if bytes.len() > remaining_total_bytes {
        return Ok(ReadRegularFile::TotalBudgetExceeded);
    }
    let text = String::from_utf8(bytes)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    Ok(ReadRegularFile::Text(text))
}

fn is_markdown(path: &Path) -> bool {
    matches!(
        path.extension()
            .and_then(|extension| extension.to_str())
            .map(str::to_ascii_lowercase)
            .as_deref(),
        Some("md" | "markdown" | "mdown" | "mdx" | "mkd")
    )
}

/// Folds a Markdown destination into a vault-relative key without extension.
///
/// Leading `/` is vault-root-relative. `..` that would leave the vault is
/// refused. Schemes, protocol-relative URLs, bare anchors, and empty paths
/// are refused.
pub(crate) fn normalize_markdown_target(from_path: &str, target: &str) -> Option<String> {
    let decoded = percent_decode_once(target);
    let trimmed = decoded.trim();
    if trimmed.is_empty() || trimmed.starts_with('#') || trimmed.starts_with("//") {
        return None;
    }
    if has_url_scheme(trimmed) {
        return None;
    }
    let path_part = trimmed
        .split_once('#')
        .map(|(path, _)| path)
        .unwrap_or(trimmed)
        .trim();
    if path_part.is_empty() {
        return None;
    }

    let (base_dir, relative) = if let Some(rest) = path_part.strip_prefix('/') {
        ("", rest.trim_start_matches('/'))
    } else {
        let relative = path_part.trim_start_matches("./");
        (parent_dir(from_path), relative)
    };
    if relative.is_empty() {
        return None;
    }

    let folded = fold_vault_path(base_dir, relative)?;
    let without_extension = strip_markdown_extension(&folded);
    if without_extension.is_empty() {
        return None;
    }
    Some(without_extension.to_lowercase())
}

pub(crate) fn parent_dir(path: &str) -> &str {
    match path.rsplit_once('/') {
        Some((parent, _)) => parent,
        None => "",
    }
}

/// Joins `relative` onto `base_dir` while folding `.` / `..`. Climbing above
/// the vault root returns `None`.
pub(crate) fn fold_vault_path(base_dir: &str, relative: &str) -> Option<String> {
    let mut parts: Vec<&str> = Vec::new();
    if !base_dir.is_empty() {
        parts.extend(base_dir.split('/').filter(|part| !part.is_empty()));
    }
    for component in relative.split('/') {
        match component {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            other => parts.push(other),
        }
    }
    Some(parts.join("/"))
}

#[cfg(all(test, target_os = "macos"))]
mod read_tests {
    use super::read_regular_file;
    use std::os::unix::fs::OpenOptionsExt;
    use std::time::{Duration, Instant};

    #[test]
    fn bounded_reader_rejects_a_fifo_without_waiting_for_a_writer() {
        const O_NONBLOCK: i32 = 0x0004;
        let root = std::env::temp_dir().join(format!(
            "markdev-vault-fifo-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let fifo = root.join("Swapped.md");
        let status = std::process::Command::new("mkfifo")
            .arg(&fifo)
            .status()
            .expect("launch mkfifo");
        assert!(status.success(), "mkfifo failed: {status}");
        let fifo = std::fs::canonicalize(fifo).expect("canonical FIFO path");

        // The delayed nonblocking writer exists only to release the old,
        // vulnerable O_RDONLY open. A hardened reader returns before it runs.
        let writer_path = fifo.clone();
        let writer = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            let _ = std::fs::OpenOptions::new()
                .write(true)
                .custom_flags(O_NONBLOCK)
                .open(writer_path);
        });

        let started = Instant::now();
        let result = read_regular_file(&fifo, 1_024, 1_024);
        let elapsed = started.elapsed();
        writer.join().unwrap();
        let _ = std::fs::remove_dir_all(&root);

        assert!(result.is_err(), "a FIFO was accepted as note text");
        assert!(
            elapsed < Duration::from_millis(100),
            "opening a FIFO blocked for {elapsed:?}"
        );
    }
}

/// The text of a 1-based line, trimmed for display.
fn line_text(text: &str, line: u32) -> String {
    text.lines()
        .nth(line.saturating_sub(1) as usize)
        .unwrap_or("")
        .trim()
        .to_string()
}

fn line_number(text: &str, byte: usize) -> u32 {
    text[..byte.min(text.len())]
        .bytes()
        .filter(|&b| b == b'\n')
        .count() as u32
        + 1
}

/// Byte offset of `needle` in `haystack` as a whole word, case-insensitively.
///
/// The search cannot simply run on a lowercased copy: folding can change
/// byte length ('İ' lowers to i plus a combining dot), which shifts every
/// offset after it onto the wrong character — and the offset is the one
/// thing this function exists to produce. It therefore lowercases once into
/// a parallel string that remembers, for each of its own bytes, the byte of
/// `haystack` it came from; matches are found in the copy and mapped back,
/// and word boundaries are checked on the original.
fn find_whole_word(haystack: &str, needle: &str) -> Option<usize> {
    if needle.is_empty() {
        return None;
    }
    let mut lowered = String::with_capacity(haystack.len());
    let mut origins: Vec<usize> = Vec::with_capacity(haystack.len() + 1);
    for (byte, ch) in haystack.char_indices() {
        for folded in ch.to_lowercase() {
            // One entry per *byte* of the folded character: the map is
            // indexed by `lowered`'s byte offsets, and a fold such as the
            // combining dot above occupies two.
            let mut encoded = [0u8; 4];
            for _ in folded.encode_utf8(&mut encoded).as_bytes() {
                origins.push(byte);
            }
            lowered.push(folded);
        }
    }
    origins.push(haystack.len());

    let lower_needle = needle.to_lowercase();
    let mut from = 0usize;
    while let Some(found) = lowered[from..].find(&lower_needle) {
        let start = from + found;
        let end = start + lower_needle.len();
        let orig_start = origins[start];
        let orig_end = origins[end];

        let before_ok = orig_start == 0
            || !haystack[..orig_start]
                .chars()
                .next_back()
                .is_some_and(|c| c.is_alphanumeric() || c == '_');
        let after_ok = orig_end >= haystack.len()
            || !haystack[orig_end..]
                .chars()
                .next()
                .is_some_and(|c| c.is_alphanumeric() || c == '_');

        if before_ok && after_ok {
            return Some(orig_start);
        }
        from = start + lower_needle.len().max(1);
        if from >= lowered.len() {
            break;
        }
    }
    None
}

/// UTF-16 offset of the line carrying Obsidian block id `^id`.
fn block_offset(text: &str, id: &str) -> Option<u32> {
    if id.is_empty() {
        return None;
    }
    let literal = markdev_md::obsidian::verbatim_ranges(text);
    markdev_md::obsidian::block_ids(text, &literal)
        .into_iter()
        .find(|block| text[block.id.clone()].eq_ignore_ascii_case(id))
        .map(|block| {
            let line_start = text[..block.marker.start].rfind('\n').map_or(0, |i| i + 1);
            // A standalone `^id` line names the block above it, past any
            // blank line Obsidian asks for after a table or quote.
            let mut start = line_start;
            if text[line_start..block.marker.start].trim().is_empty() {
                while start > 0 {
                    let previous = text[..start - 1].rfind('\n').map_or(0, |i| i + 1);
                    start = previous;
                    if !text[previous..]
                        .lines()
                        .next()
                        .unwrap_or("")
                        .trim()
                        .is_empty()
                    {
                        break;
                    }
                }
            }
            text[..start].encode_utf16().count() as u32
        })
}
