//! Integration tests for incremental indexing, structurally-shared snapshots,
//! the background `VaultService`, and the lock-free snapshot C FFI.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Barrier};
use std::thread;

use markdev_vault::{Graph, GraphQuery, Note, Vault, VaultService, VaultSnapshot};

struct TempDir(PathBuf);

impl TempDir {
    fn new(prefix: &str) -> Self {
        static COUNTER: AtomicUsize = AtomicUsize::new(0);
        let id = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "markdev_vault_service_{prefix}_{}_{id}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path).expect("create temp dir");
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn build_from_map(notes: &BTreeMap<String, String>) -> Vault {
    let parsed: Vec<Note> = notes
        .iter()
        .map(|(p, t)| Note::parse(p.clone(), t))
        .collect();
    Vault::build(PathBuf::from("/tmp/markdev-test-vault"), parsed)
}

fn assert_snapshot_matches_fresh(snap: &VaultSnapshot, notes: &BTreeMap<String, String>) {
    let fresh_vault = build_from_map(notes);
    let fresh = fresh_vault.snapshot();

    assert_eq!(snap.note_count(), fresh.note_count());
    assert_eq!(snap.note_paths(), fresh.note_paths());
    assert_eq!(snap.tags(), fresh.tags());
    assert_eq!(snap.broken_links(), fresh.broken_links());

    for path in notes.keys() {
        assert_eq!(
            snap.backlinks(path),
            fresh.backlinks(path),
            "backlinks mismatch for {path}"
        );
        assert_eq!(
            snap.links(path),
            fresh.links(path),
            "links mismatch for {path}"
        );
        assert_eq!(
            snap.unlinked_mentions(path),
            fresh.unlinked_mentions(path),
            "unlinked_mentions mismatch for {path}"
        );
        assert_eq!(
            snap.note(path).map(|n| &n.headings),
            fresh.note(path).map(|n| &n.headings),
            "headings mismatch for {path}"
        );
    }

    for tag in fresh.tags() {
        assert_eq!(
            snap.notes_with_tag(&tag.tag),
            fresh.notes_with_tag(&tag.tag),
            "notes_with_tag mismatch for {}",
            tag.tag
        );
    }

    for query in [
        "alpha",
        "beta",
        "gamma",
        "shared",
        "project",
        "alpha beta",
        "rust",
        "nonexistent",
    ] {
        assert_eq!(
            snap.search(query, 20),
            fresh.search(query, 20),
            "search mismatch for query {query:?}"
        );
    }

    for target in ["Alpha", "Beta", "sub/Alpha", "Missing", "Gamma"] {
        assert_eq!(
            snap.resolve(target, None),
            fresh.resolve(target, None),
            "resolve mismatch for {target:?}"
        );
        for from in notes.keys() {
            assert_eq!(
                snap.resolve_from(from, target, None),
                fresh.resolve_from(from, target, None),
                "resolve_from({from:?}, {target:?}) mismatch"
            );
        }
    }

    let g_snap = Graph::build_from_snapshot(snap, &GraphQuery::default());
    let g_fresh = Graph::build_from_snapshot(&fresh, &GraphQuery::default());
    assert_eq!(g_snap.nodes.len(), g_fresh.nodes.len());
    assert_eq!(g_snap.edges.len(), g_fresh.edges.len());
}

#[test]
fn incremental_updates_removals_and_batches_match_full_rebuild() {
    let mut notes = BTreeMap::new();
    notes.insert(
        "Alpha.md".into(),
        "# Alpha\nLinks to [[Beta]] and [[Gamma]]. Also mentions Delta.\n#rust #project".into(),
    );
    notes.insert(
        "Beta.md".into(),
        "# Beta\nBack to [[Alpha]] and [[sub/Alpha]]. Mentions Alpha in prose.\n#project".into(),
    );
    notes.insert(
        "sub/Alpha.md".into(),
        "# Nested Alpha\nLinks to [[Beta]] and [[Missing]].".into(),
    );
    notes.insert(
        "Delta.md".into(),
        "# Delta\nPlain note referencing Beta and Gamma.".into(),
    );

    let mut vault = build_from_map(&notes);
    assert_snapshot_matches_fresh(&vault.snapshot(), &notes);

    // 1. Add a note that resolves previously broken [[Gamma]] link.
    notes.insert(
        "Gamma.md".into(),
        "# Gamma\nNow exists and links [[Delta]].\n#rust".into(),
    );
    assert!(vault.update("Gamma.md", &notes["Gamma.md"]));
    assert_snapshot_matches_fresh(&vault.snapshot(), &notes);

    // 2. Edit an existing note: change links, tags, and search tokens.
    notes.insert(
        "Alpha.md".into(),
        "# Alpha Updated\nLinks to [[Delta]] only. Mentions Beta and Gamma.\n#updated".into(),
    );
    assert!(vault.update("Alpha.md", &notes["Alpha.md"]));
    assert_snapshot_matches_fresh(&vault.snapshot(), &notes);

    // 3. No-op update with identical bytes returns false.
    assert!(!vault.update("Alpha.md", &notes["Alpha.md"]));

    // 4. Remove ambiguous note `sub/Alpha.md` — changes resolution of `[[Alpha]]`.
    notes.remove("sub/Alpha.md");
    vault.remove("sub/Alpha.md");
    assert_snapshot_matches_fresh(&vault.snapshot(), &notes);

    // 5. Apply a coalesced batch with both updates and removals.
    notes.remove("Delta.md");
    notes.insert(
        "Beta.md".into(),
        "# Beta Revised\nLinks to [[Gamma]] and [[Alpha]]. #rust".into(),
    );
    notes.insert(
        "Epsilon.md".into(),
        "# Epsilon\nLinks to [[Alpha]] and mentions Beta.".into(),
    );
    let updates = vec![
        ("Beta.md".to_string(), notes["Beta.md"].clone()),
        ("Epsilon.md".to_string(), notes["Epsilon.md"].clone()),
    ];
    let removals = vec!["Delta.md".to_string()];
    assert_eq!(vault.apply_batch(updates, removals), 3);
    assert_snapshot_matches_fresh(&vault.snapshot(), &notes);
}

#[test]
fn unlinked_mentions_prefilter_preserves_exact_unicode_and_hyphen_semantics() {
    let mut notes = BTreeMap::new();
    notes.insert("Alpha.md".into(), "# Alpha\nBody.".into());
    notes.insert("Béta.md".into(), "# Béta\nBody.".into());
    notes.insert("İstanbul.md".into(), "# İstanbul\nBody.".into());
    notes.insert("日本語.md".into(), "# 日本語\nBody.".into());
    notes.insert("C++.md".into(), "# C++\nBody.".into());
    notes.insert(
        "Prose.md".into(),
        concat!(
            "Hyphenated Alpha-Beta mentions Alpha inside a hyphen compound.\n",
            "Accented Béta and uppercase BÉTA appear here.\n",
            "Turkish İstanbul and lowercase i\u{307}stanbul.\n",
            "Japanese text 日本語 here.\n",
            "Punctuation C++ mention.\n",
        )
        .into(),
    );
    notes.insert(
        "Linked.md".into(),
        "Already links to [[Alpha]] so Alpha mentions here are excluded.".into(),
    );

    let vault = build_from_map(&notes);
    let snap = vault.snapshot();

    // Hyphenated `Alpha-Beta` must still match `Alpha` as a whole word!
    let alpha_mentions = snap.unlinked_mentions("Alpha.md");
    assert!(
        alpha_mentions
            .iter()
            .any(|m| m.path == "Prose.md" && m.context.contains("Alpha-Beta")),
        "expected Alpha-Beta mention, got {alpha_mentions:?}"
    );
    assert_eq!(alpha_mentions.len(), 1);

    // Unicode accented name.
    let beta_mentions = snap.unlinked_mentions("Béta.md");
    assert_eq!(beta_mentions.len(), 1, "got {beta_mentions:?}");

    // Turkish dotted İ (expands to combining dot on to_lowercase).
    let istanbul_mentions = snap.unlinked_mentions("İstanbul.md");
    assert!(!istanbul_mentions.is_empty(), "expected İstanbul mention");

    // CJK script name (no spaces around words).
    let jp_mentions = snap.unlinked_mentions("日本語.md");
    assert_eq!(jp_mentions.len(), 1, "got {jp_mentions:?}");

    // Punctuation-containing name.
    let cpp_mentions = snap.unlinked_mentions("C++.md");
    assert_eq!(cpp_mentions.len(), 1, "got {cpp_mentions:?}");
}

#[test]
fn structural_sharing_reuses_unchanged_notes_and_search_buckets() {
    let mut notes = BTreeMap::new();
    for i in 0..200 {
        notes.insert(
            format!("note-{i:03}.md"),
            format!(
                "# Note {i}\nBody with unique token tok{i:03} and [[note-{:03}]].",
                (i + 1) % 200
            ),
        );
    }

    let mut vault = build_from_map(&notes);
    let before = vault.snapshot();

    vault.update("note-000.md", "# Note 0 edited\nNew token zzzzzunique.");
    let after = vault.snapshot();

    assert_ne!(before.revision(), after.revision());

    // Unchanged notes share the exact same Arc<Note> allocation.
    let unchanged_shared = (1..200)
        .filter(|i| {
            let p = format!("note-{i:03}.md");
            match (before.note_arc(&p), after.note_arc(&p)) {
                (Some(a), Some(b)) => Arc::ptr_eq(a, b),
                _ => false,
            }
        })
        .count();
    assert_eq!(unchanged_shared, 199);

    // Search index shares >95% of its 256 buckets across a single-note edit.
    let shared_buckets = before.shared_search_buckets(&after);
    assert!(
        shared_buckets >= 245,
        "expected >=245/256 shared search buckets, got {shared_buckets}"
    );

    // Dropping the old snapshot drops its strong count to 0 immediately.
    let weak_old = Arc::downgrade(&before);
    drop(before);
    assert!(weak_old.upgrade().is_none());
}

#[test]
fn service_coalesces_burst_edits_and_serves_concurrent_readers() {
    let mut notes = BTreeMap::new();
    for i in 0..100 {
        notes.insert(
            format!("n{i:03}.md"),
            format!(
                "# Note {i}\nLinks to [[n{:03}]] and mentions n000.",
                (i + 1) % 100
            ),
        );
    }
    let service = Arc::new(VaultService::from_vault(build_from_map(&notes)));

    let callback_count = Arc::new(AtomicUsize::new(0));
    let cb_clone = Arc::clone(&callback_count);
    service.set_on_snapshot(Some(Box::new(move |_rev, _count| {
        cb_clone.fetch_add(1, Ordering::Relaxed);
    })));

    // Burst 200 rapid edits to the same path + concurrent readers.
    let stop_readers = Arc::new(AtomicBool::new(false));
    let barrier = Arc::new(Barrier::new(5));

    let mut readers = Vec::new();
    for _ in 0..4 {
        let svc = Arc::clone(&service);
        let stop = Arc::clone(&stop_readers);
        let b = Arc::clone(&barrier);
        readers.push(thread::spawn(move || {
            b.wait();
            let mut reads = 0usize;
            loop {
                let snap = svc.snapshot();
                let _ = snap.search("note", 10);
                let _ = snap.backlinks("n000.md");
                let _ = snap.links("n000.md");
                let _ = snap.unlinked_mentions("n000.md");
                let _ = snap.resolve("n050", None);
                reads += 1;
                if stop.load(Ordering::Relaxed) {
                    break;
                }
            }
            reads
        }));
    }

    barrier.wait();
    for i in 0..200 {
        service.enqueue_update(
            "n000.md".into(),
            format!("# Note 0 rev {i}\nLinks to [[n001]] and token burstrev{i}."),
        );
    }

    let rev = service.flush();
    stop_readers.store(true, Ordering::Relaxed);

    for reader in readers {
        let reads = reader.join().expect("reader thread");
        assert!(reads > 0);
    }

    assert!(rev > 0);
    let final_snap = service.snapshot();
    assert_eq!(final_snap.revision(), rev);
    let hits = final_snap.search("burstrev199", 5);
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].path, "n000.md");
    assert!(callback_count.load(Ordering::Relaxed) >= 1);
}

#[test]
fn service_rename_sync_moves_file_and_updates_snapshot_atomically() {
    let dir = TempDir::new("rename");
    std::fs::write(dir.path().join("Old.md"), "Body without heading.").unwrap();
    std::fs::write(dir.path().join("Ref.md"), "See [[Old]] for details.").unwrap();

    let service = VaultService::open(dir.path());
    let rev_before = service.revision();

    let outcome = service
        .rename_sync("Old.md".into(), "New.md".into())
        .expect("rename outcome");
    assert!(outcome.complete);
    assert_eq!(outcome.rewritten_notes, 1);
    assert_eq!(outcome.rewritten_links, 1);

    assert!(service.revision() > rev_before);
    let snap = service.snapshot();
    assert_eq!(
        snap.resolve("New", None).map(|r| r.path),
        Some("New.md".to_string())
    );
    assert_eq!(snap.resolve("Old", None), None);
    assert_eq!(snap.backlinks("New.md").len(), 1);
    assert_eq!(snap.backlinks("New.md")[0].path, "Ref.md");
}

#[cfg(feature = "ffi")]
#[test]
fn ffi_snapshot_queries_enqueue_batch_and_callback_lifecycle() {
    use std::ffi::{c_void, CStr, CString};
    use std::ptr;

    struct CallbackState {
        calls: AtomicUsize,
        last_rev: AtomicUsize,
        dropped: Arc<AtomicBool>,
    }

    extern "C" fn on_snapshot(ctx: *mut c_void, revision: u64, _note_count: u32) {
        let state = unsafe { &*(ctx as *const CallbackState) };
        state.calls.fetch_add(1, Ordering::Relaxed);
        state.last_rev.store(revision as usize, Ordering::Relaxed);
    }

    extern "C" fn on_drop(ctx: *mut c_void) {
        let boxed = unsafe { Box::from_raw(ctx as *mut CallbackState) };
        boxed.dropped.store(true, Ordering::SeqCst);
    }

    let dir = TempDir::new("ffi");
    std::fs::write(dir.path().join("A.md"), "# A\nLinks to [[B]].").unwrap();
    std::fs::write(dir.path().join("B.md"), "# B\nMentions A.").unwrap();

    let root_c = CString::new(dir.path().to_str().unwrap()).unwrap();
    let handle = unsafe { markdev::ffi::md_vault_open(root_c.as_ptr()) };
    assert!(!handle.is_null());

    let dropped = Arc::new(AtomicBool::new(false));
    let state = Box::new(CallbackState {
        calls: AtomicUsize::new(0),
        last_rev: AtomicUsize::new(0),
        dropped: Arc::clone(&dropped),
    });
    let state_ptr = Box::into_raw(state) as *mut c_void;

    unsafe {
        markdev::ffi::md_vault_set_on_snapshot(handle, Some(on_snapshot), state_ptr, Some(on_drop));
    }

    // Enqueue update + flush.
    let path = b"C.md";
    let text = b"# C\nLinks to [[A]] and mentions B.\n#newtag";
    let accepted = unsafe {
        markdev::ffi::md_vault_enqueue_update(
            handle,
            path.as_ptr(),
            path.len(),
            text.as_ptr(),
            text.len(),
        )
    };
    assert_eq!(accepted, markdev::ffi::VAULT_ENQUEUE_ACCEPTED);

    let rev = unsafe { markdev::ffi::md_vault_flush(handle) };
    assert!(rev >= 1);

    // Acquire immutable snapshot and run lock-free queries.
    let snap = unsafe { markdev::ffi::md_vault_snapshot(handle) };
    assert!(!snap.is_null());
    assert_eq!(
        unsafe { markdev::ffi::md_vault_snapshot_revision(snap) },
        rev
    );
    assert_eq!(
        unsafe { markdev::ffi::md_vault_snapshot_note_count(snap) },
        3
    );

    let a_c = CString::new("A.md").unwrap();
    let backlinks_ptr = unsafe { markdev::ffi::md_vault_snapshot_backlinks(snap, a_c.as_ptr()) };
    let backlinks_json = unsafe { CStr::from_ptr(backlinks_ptr) }.to_str().unwrap();
    assert!(
        backlinks_json.contains("C.md"),
        "backlinks: {backlinks_json}"
    );

    let b_c = CString::new("B.md").unwrap();
    let mentions_ptr =
        unsafe { markdev::ffi::md_vault_snapshot_unlinked_mentions(snap, b_c.as_ptr()) };
    let mentions_json = unsafe { CStr::from_ptr(mentions_ptr) }.to_str().unwrap();
    assert!(mentions_json.contains("C.md"), "mentions: {mentions_json}");

    let query_c = CString::new("newtag").unwrap();
    let search_ptr = unsafe { markdev::ffi::md_vault_snapshot_search(snap, query_c.as_ptr(), 10) };
    let search_json = unsafe { CStr::from_ptr(search_ptr) }.to_str().unwrap();
    assert!(search_json.contains("C.md"), "search: {search_json}");

    let graph_ptr = unsafe {
        markdev::ffi::md_vault_snapshot_graph(snap, ptr::null(), 0, ptr::null(), ptr::null())
    };
    let graph_json = unsafe { CStr::from_ptr(graph_ptr) }.to_str().unwrap();
    assert!(graph_json.contains("nodes"), "graph: {graph_json}");

    // Apply JSON batch.
    let batch_json = br##"{"updates":[{"path":"D.md","text":"# D\n[[A]]"}],"removals":["C.md"]}"##;
    let mut changed: u32 = 0;
    let ok = unsafe {
        markdev::ffi::md_vault_apply_batch(
            handle,
            batch_json.as_ptr(),
            batch_json.len(),
            &mut changed,
        )
    };
    assert!(ok);
    assert_eq!(changed, 2);

    // Snapshot captured BEFORE batch still sees 3 notes including C.md!
    assert_eq!(
        unsafe { markdev::ffi::md_vault_snapshot_note_count(snap) },
        3
    );

    // New snapshot sees D.md and not C.md.
    let snap2 = unsafe { markdev::ffi::md_vault_snapshot(handle) };
    assert_eq!(
        unsafe { markdev::ffi::md_vault_snapshot_note_count(snap2) },
        3
    );
    let paths_ptr = unsafe { markdev::ffi::md_vault_snapshot_note_paths(snap2) };
    let paths_json = unsafe { CStr::from_ptr(paths_ptr) }.to_str().unwrap();
    assert!(paths_json.contains("D.md"));
    assert!(!paths_json.contains("C.md"));

    // Freeing vault handle stops worker and invokes drop_context exactly once.
    assert!(!dropped.load(Ordering::SeqCst));
    unsafe { markdev::ffi::md_vault_free(handle) };
    assert!(dropped.load(Ordering::SeqCst));

    // Snapshots remain valid even after the VaultHandle has been freed!
    assert_eq!(
        unsafe { markdev::ffi::md_vault_snapshot_note_count(snap) },
        3
    );
    assert_eq!(
        unsafe { markdev::ffi::md_vault_snapshot_note_count(snap2) },
        3
    );

    unsafe {
        markdev::ffi::md_vault_snapshot_free(snap);
        markdev::ffi::md_vault_snapshot_free(snap2);
    }

    // Null handle safety.
    assert!(unsafe { markdev::ffi::md_vault_snapshot(ptr::null()) }.is_null());
    assert_eq!(unsafe { markdev::ffi::md_vault_flush(ptr::null()) }, 0);
    assert_eq!(
        unsafe {
            markdev::ffi::md_vault_enqueue_update(ptr::null(), ptr::null(), 0, ptr::null(), 0)
        },
        markdev::ffi::VAULT_ENQUEUE_REJECTED
    );
}
