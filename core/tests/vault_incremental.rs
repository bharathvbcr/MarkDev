//! Property: however a vault got to its current notes — single updates,
//! removals, coalesced batches, note renames and directory renames, in any
//! order — its incrementally maintained index answers every query exactly as
//! `Vault::build` over the same final notes does.
//!
//! `Vault` keeps reverse indexes (names, link targets, backlinks, search
//! postings) that are patched per edit rather than rebuilt. Each is a place
//! where a stale entry can survive an edit, and none of them is visible to a
//! test that only checks the note that was edited. Comparing the whole query
//! surface against a fresh build after every step is what catches that.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use markdev_vault::{
    Graph, GraphQuery, Note, Vault, VaultReplaceRequest, VaultSearchQuery, VaultService,
    VaultSnapshot,
};
use proptest::prelude::*;

const PATHS: &[&str] = &[
    "Alpha.md",
    "Beta.md",
    "Gamma.md",
    "sub/Alpha.md",
    "sub/Gamma.md",
    "Projects/Plan.md",
    "Projects/deep/Spec.md",
];

const DIRECTORIES: &[&str] = &["sub", "Projects", "Projects/deep", "Archive", "Archive/old"];

/// Pieces a note is assembled from: bare, path-qualified and aliased
/// wikilinks, relative and rooted Markdown links, tags, prose mentions, and
/// frontmatter aliases — including one that collides with a note's name.
const FRAGMENTS: &[&str] = &[
    "[[Alpha]]",
    "[[Beta]]",
    "[[Gamma|the third]]",
    "[[sub/Alpha]]",
    "[[Spec]]",
    "[[Plan#Goals]]",
    "[[Roadmap]]",
    "[a](Alpha.md)",
    "[b](../Beta.md)",
    "[c](Projects/Plan.md)",
    "[d](./Gamma.md)",
    "[e](/Projects/deep/Spec.md)",
    "[f](deep/Spec.md)",
    "#rust",
    "#project/core",
    "Alpha appears in prose.",
    "Plan and Spec in prose.",
    "`[[Beta]]` in code.",
];

const FRONTMATTER: &[&str] = &[
    "",
    "---\naliases: [Roadmap]\n---\n",
    "---\naliases: [Beta]\ntags: [aliased]\n---\n",
];

#[derive(Debug, Clone)]
enum Op {
    Update(usize, String),
    Remove(usize),
    Batch(Vec<(usize, String)>, Vec<usize>),
    RenameNote(usize, usize),
    RenameDirectory(usize, usize),
    Replace(usize, usize),
}

/// Find-and-replace pairs that move links, names, aliases and tags.
const REPLACEMENTS: &[(&str, &str)] = &[
    ("Alpha", "Gamma"),
    ("Spec", "Plan"),
    ("#rust", "#go"),
    ("Roadmap", "Beta"),
];

fn note_text() -> impl Strategy<Value = String> {
    (
        0..FRONTMATTER.len(),
        0..PATHS.len(),
        prop::collection::vec(0..FRAGMENTS.len(), 0..6),
    )
        .prop_map(|(front, title, fragments)| {
            let mut text = String::from(FRONTMATTER[front]);
            text.push_str(&format!("# Heading {title}\n\n## Goals\n\n"));
            for fragment in fragments {
                text.push_str(FRAGMENTS[fragment]);
                text.push('\n');
            }
            text
        })
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        4 => (0..PATHS.len(), note_text()).prop_map(|(p, t)| Op::Update(p, t)),
        1 => (0..PATHS.len()).prop_map(Op::Remove),
        2 => (
            prop::collection::vec((0..PATHS.len(), note_text()), 0..4),
            prop::collection::vec(0..PATHS.len(), 0..3),
        )
            .prop_map(|(u, r)| Op::Batch(u, r)),
        2 => (0..PATHS.len(), 0..PATHS.len()).prop_map(|(f, t)| Op::RenameNote(f, t)),
        1 => (0..DIRECTORIES.len(), 0..DIRECTORIES.len())
            .prop_map(|(f, t)| Op::RenameDirectory(f, t)),
        1 => (0..REPLACEMENTS.len(), 0..2usize).prop_map(|(r, w)| Op::Replace(r, w)),
    ]
}

struct TempVault(PathBuf);

impl TempVault {
    fn new() -> Self {
        static COUNTER: AtomicUsize = AtomicUsize::new(0);
        let id = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "markdev_vault_incremental_{}_{id}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path).expect("create temp vault");
        Self(std::fs::canonicalize(&path).expect("canonical temp vault"))
    }
}

impl Drop for TempVault {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn write_note(root: &Path, path: &str, text: &str) {
    let full = root.join(path);
    std::fs::create_dir_all(full.parent().expect("note has a parent")).expect("create parent");
    std::fs::write(full, text).expect("write note");
}

/// Every Markdown note on disk, by vault-relative path.
fn notes_on_disk(root: &Path) -> BTreeMap<String, String> {
    let mut notes = BTreeMap::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(directory) = pending.pop() {
        for entry in std::fs::read_dir(&directory).expect("read vault directory") {
            let path = entry.expect("directory entry").path();
            if path.is_dir() {
                pending.push(path);
            } else if path.extension().is_some_and(|ext| ext == "md") {
                let relative = path
                    .strip_prefix(root)
                    .expect("inside the vault")
                    .to_string_lossy()
                    .replace('\\', "/");
                notes.insert(relative, std::fs::read_to_string(&path).expect("read note"));
            }
        }
    }
    notes
}

fn assert_matches_rebuild(snapshot: &VaultSnapshot, notes: &BTreeMap<String, String>, root: &Path) {
    let rebuilt = Vault::build(
        root.to_path_buf(),
        notes
            .iter()
            .map(|(p, t)| Note::parse(p.clone(), t))
            .collect(),
    );
    let fresh = rebuilt.snapshot();

    assert_eq!(snapshot.note_paths(), fresh.note_paths(), "note set");
    assert_eq!(snapshot.tags(), fresh.tags(), "tags");
    assert_eq!(
        snapshot.broken_links(),
        fresh.broken_links(),
        "broken links"
    );
    for tag in fresh.tags() {
        assert_eq!(
            snapshot.notes_with_tag(&tag.tag),
            fresh.notes_with_tag(&tag.tag),
            "notes tagged {}",
            tag.tag
        );
    }
    for path in notes.keys() {
        assert_eq!(
            snapshot.note(path).map(|n| &n.text),
            fresh.note(path).map(|n| &n.text),
            "text of {path}"
        );
        assert_eq!(
            snapshot.backlinks(path),
            fresh.backlinks(path),
            "backlinks of {path}"
        );
        assert_eq!(snapshot.links(path), fresh.links(path), "links of {path}");
        assert_eq!(
            snapshot.unlinked_mentions(path),
            fresh.unlinked_mentions(path),
            "unlinked mentions of {path}"
        );
    }
    for target in [
        "Alpha",
        "Beta",
        "Gamma",
        "Spec",
        "Plan",
        "Roadmap",
        "sub/Alpha",
        "Projects/Plan",
        "Archive/Plan",
    ] {
        assert_eq!(
            snapshot.resolve(target, None),
            fresh.resolve(target, None),
            "resolve {target}"
        );
        for from in notes.keys() {
            assert_eq!(
                snapshot.resolve_from(from, target, None),
                fresh.resolve_from(from, target, None),
                "resolve {target} from {from}"
            );
        }
    }
    for query in ["alpha", "plan spec", "heading", "rust", "roadmap", "prose"] {
        assert_eq!(
            snapshot.search(query, 50),
            fresh.search(query, 50),
            "search {query}"
        );
    }
    let graph = Graph::build_from_snapshot(snapshot, &GraphQuery::default());
    let fresh_graph = Graph::build_from_snapshot(&fresh, &GraphQuery::default());
    assert_eq!(graph.nodes, fresh_graph.nodes, "graph nodes");
    assert_eq!(graph.edges, fresh_graph.edges, "graph edges");
}

fn apply(vault: &mut Vault, root: &Path, op: &Op) {
    match op {
        Op::Update(path, text) => {
            write_note(root, PATHS[*path], text);
            vault.update(PATHS[*path], text);
        }
        Op::Remove(path) => {
            let _ = std::fs::remove_file(root.join(PATHS[*path]));
            vault.remove(PATHS[*path]);
        }
        Op::Batch(updates, removals) => {
            // The batch's own rule: a removal of a path wins over an update
            // to it. Disk is written to agree.
            for (path, text) in updates {
                write_note(root, PATHS[*path], text);
            }
            for path in removals {
                let _ = std::fs::remove_file(root.join(PATHS[*path]));
            }
            vault.apply_batch(
                updates
                    .iter()
                    .map(|(p, t)| (PATHS[*p].to_string(), t.clone()))
                    .collect(),
                removals.iter().map(|p| PATHS[*p].to_string()).collect(),
            );
        }
        Op::RenameNote(from, to) => {
            vault.rename_note(PATHS[*from], PATHS[*to]);
        }
        Op::RenameDirectory(from, to) => {
            vault.rename_directory(DIRECTORIES[*from], DIRECTORIES[*to]);
        }
        Op::Replace(pair, whole_word) => {
            vault.replace_in_vault(&previewed_replace(
                &vault.snapshot(),
                *pair,
                *whole_word == 1,
            ));
        }
    }
}

/// A replace request as the panel sends it: carrying the fingerprint of
/// every file its preview showed.
fn previewed_replace(
    snapshot: &VaultSnapshot,
    pair: usize,
    whole_word: bool,
) -> VaultReplaceRequest {
    let (find, replace) = REPLACEMENTS[pair];
    let query = VaultSearchQuery {
        query: find.to_string(),
        case_sensitive: true,
        whole_word,
        ..VaultSearchQuery::default()
    };
    let expected_fingerprints = snapshot
        .search_structured(&query)
        .files
        .into_iter()
        .map(|group| (group.path, group.fingerprint))
        .collect();
    VaultReplaceRequest {
        query,
        replacement: replace.to_string(),
        expected_fingerprints,
        ..VaultReplaceRequest::default()
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    #[test]
    fn incremental_index_equals_a_rebuild_of_the_final_notes(
        initial in prop::collection::vec((0..PATHS.len(), note_text()), 1..6),
        ops in prop::collection::vec(op(), 1..14),
    ) {
        let vault_dir = TempVault::new();
        let root = vault_dir.0.as_path();
        for (path, text) in &initial {
            write_note(root, PATHS[*path], text);
        }
        let mut vault = Vault::open(root);
        assert_matches_rebuild(&vault.snapshot(), &notes_on_disk(root), root);

        for op in &ops {
            apply(&mut vault, root, op);
            assert_matches_rebuild(&vault.snapshot(), &notes_on_disk(root), root);
        }
    }
}

/// The same property through the indexing worker: directory renames and
/// replaces are synchronous requests on it, and what it publishes must be a
/// rebuild of what is on disk afterwards.
#[test]
fn service_directory_rename_and_replace_publish_a_rebuilt_snapshot() {
    let vault_dir = TempVault::new();
    let root = vault_dir.0.as_path();
    write_note(
        root,
        "Index.md",
        "# Index\n[[Projects/Plan]] [c](Projects/Plan.md) Alpha\n",
    );
    write_note(
        root,
        "Projects/Plan.md",
        "# Plan\n[[Alpha]] [s](deep/Spec.md)\n#rust\n",
    );
    write_note(root, "Projects/deep/Spec.md", "# Spec\n[[Plan]] Alpha\n");
    write_note(root, "Alpha.md", "# Alpha\n[[Spec]]\n");
    let service = VaultService::open(root);
    let start = service.revision();

    let renamed = service
        .rename_directory_sync("Projects".to_string(), "Archive/old".to_string())
        .expect("directory rename");
    assert!(renamed.complete);
    assert!(service.revision() > start);
    assert_matches_rebuild(&service.snapshot(), &notes_on_disk(root), root);
    assert!(service.snapshot().note("Archive/old/Plan.md").is_some());

    let before_replace = service.revision();
    let request = previewed_replace(&service.snapshot(), 0, true);
    let outcome = service.replace_sync(request);
    assert!(outcome.complete, "{outcome:?}");
    assert!(outcome.replaced_files > 0);
    assert!(service.revision() > before_replace);
    assert_matches_rebuild(&service.snapshot(), &notes_on_disk(root), root);
}
