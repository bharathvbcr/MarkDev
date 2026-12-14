//! Dedicated background indexing service publishing immutable [`VaultSnapshot`]s.
//!
//! # Concurrency model
//!
//! - **Single writer**: One dedicated worker thread owns the mutable [`Vault`].
//! - **Lock-free readers**: Readers call [`VaultService::snapshot`] to clone an
//!   `Arc<VaultSnapshot>` from the published slot and run every query (`search`,
//!   `resolve`, `backlinks`, `links`, `unlinked_mentions`, `graph`, etc.)
//!   concurrently without acquiring any write lock.
//! - **Coalescing ingestion**: Burst edits (`enqueue_update`, `enqueue_remove`)
//!   land in a per-path `HashMap` under a short-lived queue mutex that is never
//!   held during parsing or indexing. Repeated edits to the same path collapse
//!   before the worker wakes up, and multi-file watcher batches apply in a
//!   single incremental snapshot publication.
//! - **Clean shutdown**: Dropping [`VaultService`] signals the worker, joins
//!   the thread cleanly, and only then drops any registered notification
//!   callback, preventing dangling pointers or stale callbacks.

use std::collections::{HashMap, VecDeque};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, RwLock};
use std::thread::{self, JoinHandle};

use super::index::{
    validated_relative_path, Vault, VaultScanLimits, VaultSnapshot, DEFAULT_MAX_NOTE_BYTES,
};
use super::rename::RenameOutcome;
use super::replace::{VaultReplaceOutcome, VaultReplaceRequest};

/// Result of a synchronous single-note update through [`VaultService`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UpdateOutcome {
    Rejected,
    Unchanged,
    Changed,
}

/// Result of a synchronous coalesced batch update through [`VaultService`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BatchOutcome {
    pub changed_notes: usize,
    pub revision: u64,
    pub note_count: usize,
}

type SnapshotListener = Box<dyn Fn(u64, usize) + Send + 'static>;

enum PendingOp {
    Update(String),
    Remove,
}

enum SyncRequest {
    Update {
        path: String,
        text: String,
        reply: mpsc::SyncSender<UpdateOutcome>,
    },
    Remove {
        path: String,
        reply: mpsc::SyncSender<()>,
    },
    Batch {
        updates: Vec<(String, String)>,
        removals: Vec<String>,
        reply: mpsc::SyncSender<BatchOutcome>,
    },
    Rename {
        from: String,
        to: String,
        reply: mpsc::SyncSender<Option<RenameOutcome>>,
    },
    RenameDirectory {
        from: String,
        to: String,
        reply: mpsc::SyncSender<Option<RenameOutcome>>,
    },
    Replace {
        request: Box<VaultReplaceRequest>,
        reply: mpsc::SyncSender<VaultReplaceOutcome>,
    },
    Flush {
        reply: mpsc::SyncSender<u64>,
    },
}

#[derive(Default)]
struct IngestState {
    pending: HashMap<String, PendingOp>,
    sync_requests: VecDeque<SyncRequest>,
    closed: bool,
}

struct SharedState {
    ingest: Mutex<IngestState>,
    wake: Condvar,
    published: RwLock<Arc<VaultSnapshot>>,
    revision: AtomicU64,
    on_snapshot: Mutex<Option<SnapshotListener>>,
}

impl SharedState {
    fn publish(&self, snapshot: Arc<VaultSnapshot>) {
        let revision = snapshot.revision();
        let note_count = snapshot.note_count();
        {
            let mut slot = self
                .published
                .write()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            *slot = snapshot;
        }
        self.revision.store(revision, Ordering::Release);
        let guard = self
            .on_snapshot
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(callback) = guard.as_ref() {
            callback(revision, note_count);
        }
    }
}

/// Background Rust indexing service with immutable snapshot publication.
pub struct VaultService {
    shared: Arc<SharedState>,
    worker: Option<JoinHandle<()>>,
}

impl std::fmt::Debug for VaultService {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("VaultService")
            .field("revision", &self.revision())
            .finish()
    }
}

impl VaultService {
    /// Opens and scans `root`, then spawns the background indexing worker.
    pub fn open(root: impl AsRef<Path>) -> Self {
        Self::from_vault(Vault::open(root))
    }

    /// Opens and scans `root` with explicit bounds, then spawns the worker.
    pub fn open_with_limits(root: impl AsRef<Path>, limits: VaultScanLimits) -> Self {
        Self::from_vault(Vault::open_with_limits(root, limits))
    }

    /// Wraps an existing [`Vault`] in a dedicated background indexing worker.
    pub fn from_vault(vault: Vault) -> Self {
        let initial = vault.snapshot();
        let initial_revision = initial.revision();
        let shared = Arc::new(SharedState {
            ingest: Mutex::new(IngestState::default()),
            wake: Condvar::new(),
            published: RwLock::new(initial),
            revision: AtomicU64::new(initial_revision),
            on_snapshot: Mutex::new(None),
        });

        let worker_shared = Arc::clone(&shared);
        let worker = thread::Builder::new()
            .name("markdev-vault-indexer".to_string())
            .spawn(move || worker_loop(vault, worker_shared))
            .expect("spawn markdev vault indexer thread");

        Self {
            shared,
            worker: Some(worker),
        }
    }

    /// Returns the latest immutable snapshot without blocking on in-flight indexing.
    pub fn snapshot(&self) -> Arc<VaultSnapshot> {
        let guard = self
            .shared
            .published
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        Arc::clone(&guard)
    }

    /// Latest published snapshot revision (lock-free atomic load).
    pub fn revision(&self) -> u64 {
        self.shared.revision.load(Ordering::Acquire)
    }

    /// Registers or clears a listener invoked whenever the worker publishes a
    /// new snapshot `(revision, note_count)`.
    ///
    /// Replacing or clearing the listener synchronizes with any in-flight
    /// callback invocation so once this method returns, the previous listener
    /// will never run again.
    pub fn set_on_snapshot(&self, listener: Option<SnapshotListener>) {
        let previous = {
            let mut guard = self
                .shared
                .on_snapshot
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            std::mem::replace(&mut *guard, listener)
        };
        // Drop the previous listener outside the lock.
        drop(previous);
    }

    /// Enqueues a note update into the coalescing background channel in O(1).
    ///
    /// Repeated edits to the same path overwrite any not-yet-indexed payload
    /// before the worker parses it. Returns `false` when `path` or `text`
    /// violates vault bounds or the service is closed.
    pub fn enqueue_update(&self, path: String, text: String) -> bool {
        if validated_relative_path(&path).is_none() || text.len() > DEFAULT_MAX_NOTE_BYTES {
            return false;
        }
        let mut state = self
            .shared
            .ingest
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if state.closed {
            return false;
        }
        state.pending.insert(path, PendingOp::Update(text));
        self.shared.wake.notify_one();
        true
    }

    /// Enqueues a note removal into the coalescing background channel in O(1).
    pub fn enqueue_remove(&self, path: String) -> bool {
        if validated_relative_path(&path).is_none() {
            return false;
        }
        let mut state = self
            .shared
            .ingest
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if state.closed {
            return false;
        }
        state.pending.insert(path, PendingOp::Remove);
        self.shared.wake.notify_one();
        true
    }

    /// Applies one update synchronously through the worker thread.
    pub fn update_sync(&self, path: String, text: String) -> UpdateOutcome {
        if validated_relative_path(&path).is_none() || text.len() > DEFAULT_MAX_NOTE_BYTES {
            return UpdateOutcome::Rejected;
        }
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let mut state = self
                .shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if state.closed {
                return UpdateOutcome::Rejected;
            }
            state.sync_requests.push_back(SyncRequest::Update {
                path,
                text,
                reply: tx,
            });
            self.shared.wake.notify_one();
        }
        rx.recv().unwrap_or(UpdateOutcome::Rejected)
    }

    /// Applies one removal synchronously through the worker thread.
    pub fn remove_sync(&self, path: String) {
        if validated_relative_path(&path).is_none() {
            return;
        }
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let mut state = self
                .shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if state.closed {
                return;
            }
            state
                .sync_requests
                .push_back(SyncRequest::Remove { path, reply: tx });
            self.shared.wake.notify_one();
        }
        let _ = rx.recv();
    }

    /// Coalesces and applies a batch of updates and removals in one incremental
    /// snapshot on the worker thread.
    pub fn apply_batch_sync(
        &self,
        updates: Vec<(String, String)>,
        removals: Vec<String>,
    ) -> BatchOutcome {
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let mut state = self
                .shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if state.closed {
                let snap = self.snapshot();
                return BatchOutcome {
                    changed_notes: 0,
                    revision: snap.revision(),
                    note_count: snap.note_count(),
                };
            }
            state.sync_requests.push_back(SyncRequest::Batch {
                updates,
                removals,
                reply: tx,
            });
            self.shared.wake.notify_one();
        }
        rx.recv().unwrap_or_else(|_| {
            let snap = self.snapshot();
            BatchOutcome {
                changed_notes: 0,
                revision: snap.revision(),
                note_count: snap.note_count(),
            }
        })
    }

    /// Drains any pending coalesced edits and executes an atomic file move and
    /// link rewrite on the worker thread.
    pub fn rename_sync(&self, from: String, to: String) -> Option<RenameOutcome> {
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let mut state = self
                .shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if state.closed {
                return None;
            }
            state.sync_requests.push_back(SyncRequest::Rename {
                from,
                to,
                reply: tx,
            });
            self.shared.wake.notify_one();
        }
        rx.recv().ok().flatten()
    }

    /// Moves a directory and rewrites the links its move affects, on the
    /// worker thread, after every edit enqueued before this call.
    pub fn rename_directory_sync(&self, from: String, to: String) -> Option<RenameOutcome> {
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let mut state = self
                .shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if state.closed {
                return None;
            }
            state.sync_requests.push_back(SyncRequest::RenameDirectory {
                from,
                to,
                reply: tx,
            });
            self.shared.wake.notify_one();
        }
        rx.recv().ok().flatten()
    }

    /// Runs a vault-wide replace on the worker thread, after every edit
    /// enqueued before this call, and publishes the re-indexed notes.
    pub fn replace_sync(&self, request: VaultReplaceRequest) -> VaultReplaceOutcome {
        let refused = || VaultReplaceOutcome {
            complete: false,
            error: Some("The vault index is closed.".to_string()),
            ..VaultReplaceOutcome::default()
        };
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let mut state = self
                .shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if state.closed {
                return refused();
            }
            state.sync_requests.push_back(SyncRequest::Replace {
                request: Box::new(request),
                reply: tx,
            });
            self.shared.wake.notify_one();
        }
        rx.recv().unwrap_or_else(|_| refused())
    }

    /// Waits until all mutations enqueued before this call have been indexed
    /// and published, returning the published snapshot revision.
    pub fn flush(&self) -> u64 {
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let mut state = self
                .shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if state.closed {
                return self.revision();
            }
            state
                .sync_requests
                .push_back(SyncRequest::Flush { reply: tx });
            self.shared.wake.notify_one();
        }
        rx.recv().unwrap_or_else(|_| self.revision())
    }
}

impl Drop for VaultService {
    fn drop(&mut self) {
        {
            let mut state = self
                .shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            state.closed = true;
            state.pending.clear();
            self.shared.wake.notify_all();
        }
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        // Worker has terminated; clear listener so any user context drops cleanly.
        self.set_on_snapshot(None);
    }
}

fn worker_loop(mut vault: Vault, shared: Arc<SharedState>) {
    loop {
        let (batch, sync_req, should_exit) = {
            let mut state = shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            while state.pending.is_empty() && state.sync_requests.is_empty() && !state.closed {
                state = shared
                    .wake
                    .wait(state)
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
            }
            let batch = std::mem::take(&mut state.pending);
            let sync_req = state.sync_requests.pop_front();
            let should_exit = state.closed && batch.is_empty() && sync_req.is_none();
            (batch, sync_req, should_exit)
        };

        if should_exit {
            break;
        }

        if !batch.is_empty() {
            let mut updates = Vec::new();
            let mut removals = Vec::new();
            for (path, op) in batch {
                match op {
                    PendingOp::Update(text) => updates.push((path, text)),
                    PendingOp::Remove => removals.push(path),
                }
            }
            if vault.apply_batch(updates, removals) > 0 {
                shared.publish(vault.snapshot());
            }
        }

        if let Some(req) = sync_req {
            match req {
                SyncRequest::Update { path, text, reply } => {
                    let outcome = if vault.update(&path, &text) {
                        shared.publish(vault.snapshot());
                        UpdateOutcome::Changed
                    } else {
                        UpdateOutcome::Unchanged
                    };
                    let _ = reply.send(outcome);
                }
                SyncRequest::Remove { path, reply } => {
                    let before_rev = vault.snapshot().revision();
                    vault.remove(&path);
                    let after = vault.snapshot();
                    if after.revision() != before_rev {
                        shared.publish(after);
                    }
                    let _ = reply.send(());
                }
                SyncRequest::Batch {
                    updates,
                    removals,
                    reply,
                } => {
                    let changed_notes = vault.apply_batch(updates, removals);
                    let snap = vault.snapshot();
                    let revision = snap.revision();
                    let note_count = snap.note_count();
                    if changed_notes > 0 {
                        shared.publish(snap);
                    }
                    let _ = reply.send(BatchOutcome {
                        changed_notes,
                        revision,
                        note_count,
                    });
                }
                SyncRequest::Rename { from, to, reply } => {
                    let outcome = vault.rename_note(&from, &to);
                    if outcome.is_some() {
                        shared.publish(vault.snapshot());
                    }
                    let _ = reply.send(outcome);
                }
                SyncRequest::RenameDirectory { from, to, reply } => {
                    let before = vault.snapshot().revision();
                    let outcome = vault.rename_directory(&from, &to);
                    let after = vault.snapshot();
                    if after.revision() != before {
                        shared.publish(after);
                    }
                    let _ = reply.send(outcome);
                }
                SyncRequest::Replace { request, reply } => {
                    let before = vault.snapshot().revision();
                    let outcome = vault.replace_in_vault(&request);
                    let after = vault.snapshot();
                    if after.revision() != before {
                        shared.publish(after);
                    }
                    let _ = reply.send(outcome);
                }
                SyncRequest::Flush { reply } => {
                    let _ = reply.send(vault.snapshot().revision());
                }
            }
        }
    }
}
