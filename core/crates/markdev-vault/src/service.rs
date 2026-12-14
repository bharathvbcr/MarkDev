//! Dedicated background indexing service publishing immutable [`VaultSnapshot`]s.
//!
//! # Concurrency model
//!
//! - **Single writer**: One dedicated worker thread owns the mutable [`Vault`].
//! - **Lock-free readers**: Readers call [`VaultService::snapshot`] to clone an
//!   `Arc<VaultSnapshot>` from the published slot and run every query (`search`,
//!   `resolve`, `backlinks`, `links`, `unlinked_mentions`, `graph`, etc.)
//!   concurrently without acquiring any write lock.
//! - **Coalescing, ordered ingestion**: Burst edits (`enqueue_update`,
//!   `enqueue_remove`) land in a per-path `HashMap` under a short-lived queue
//!   mutex that is never held during parsing or indexing. Repeated edits to the
//!   same path collapse before the worker wakes up, and multi-file watcher
//!   batches apply in a single incremental snapshot publication.
//! - **Arrival order is preserved**: edits coalesce only with the edits queued
//!   next to them. A synchronous request (rename, replace, batch, flush) closes
//!   the current group, so it sees every edit enqueued before it and none
//!   enqueued after it, and an edit enqueued after it is applied after it.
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

/// One entry of the worker's queue, in arrival order.
enum Queued {
    /// Edits that arrived back to back, coalesced per path.
    Edits(HashMap<String, PendingOp>),
    Sync(SyncRequest),
}

#[derive(Default)]
struct IngestState {
    queue: VecDeque<Queued>,
    closed: bool,
}

impl IngestState {
    /// Coalesces with the edits at the back of the queue, or opens a new
    /// group behind whatever synchronous request is last.
    fn push_edit(&mut self, path: String, op: PendingOp) {
        if let Some(Queued::Edits(edits)) = self.queue.back_mut() {
            edits.insert(path, op);
            return;
        }
        let mut edits = HashMap::new();
        edits.insert(path, op);
        self.queue.push_back(Queued::Edits(edits));
    }

    fn push_sync(&mut self, request: SyncRequest) {
        self.queue.push_back(Queued::Sync(request));
    }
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
        state.push_edit(path, PendingOp::Update(text));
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
        state.push_edit(path, PendingOp::Remove);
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
            state.push_sync(SyncRequest::Update {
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
            state.push_sync(SyncRequest::Remove { path, reply: tx });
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
            state.push_sync(SyncRequest::Batch {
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
            state.push_sync(SyncRequest::Rename {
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
            state.push_sync(SyncRequest::RenameDirectory {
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
            state.push_sync(SyncRequest::Replace {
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
            state.push_sync(SyncRequest::Flush { reply: tx });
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
            // Edits nobody waits on are dropped; synchronous callers are
            // still answered, in order.
            state
                .queue
                .retain(|queued| matches!(queued, Queued::Sync(_)));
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
        let next = {
            let mut state = shared
                .ingest
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            while state.queue.is_empty() && !state.closed {
                state = shared
                    .wake
                    .wait(state)
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
            }
            state.queue.pop_front()
        };

        let Some(next) = next else {
            // Closed, and nothing left to answer.
            break;
        };

        let req = match next {
            Queued::Edits(batch) => {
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
                continue;
            }
            Queued::Sync(req) => req,
        };

        {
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

#[cfg(test)]
impl VaultService {
    /// Synchronous requests waiting for the worker.
    fn queued_sync_requests(&self) -> usize {
        self.shared
            .ingest
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .queue
            .iter()
            .filter(|queued| matches!(queued, Queued::Sync(_)))
            .count()
    }
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;
    use std::sync::mpsc;
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    use super::*;
    use crate::note::Note;

    /// Parks the worker inside its first snapshot callback until released.
    fn park_worker_on_first_publish(
        service: &VaultService,
    ) -> (mpsc::Receiver<()>, mpsc::SyncSender<()>) {
        let (entered_tx, entered_rx) = mpsc::sync_channel::<()>(1);
        let (release_tx, release_rx) = mpsc::sync_channel::<()>(1);
        let parked = Mutex::new(Some((entered_tx, release_rx)));
        service.set_on_snapshot(Some(Box::new(move |_, _| {
            let first = parked
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .take();
            if let Some((entered, release)) = first {
                let _ = entered.send(());
                let _ = release.recv();
            }
        })));
        (entered_rx, release_tx)
    }

    fn wait_for_queued_sync_request(service: &VaultService) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while service.queued_sync_requests() == 0 {
            assert!(Instant::now() < deadline, "sync request never queued");
            std::thread::yield_now();
        }
    }

    #[test]
    fn an_edit_enqueued_after_a_sync_request_is_applied_after_it() {
        let vault = Vault::build(
            PathBuf::from("/markdev-service-ordering"),
            vec![Note::parse("n.md".to_string(), "start")],
        );
        let service = VaultService::from_vault(vault);
        let (entered, release) = park_worker_on_first_publish(&service);

        assert!(service.enqueue_update("other.md".to_string(), "busy".to_string()));
        entered
            .recv_timeout(Duration::from_secs(10))
            .expect("worker published");

        std::thread::scope(|scope| {
            let earlier =
                scope.spawn(|| service.update_sync("n.md".to_string(), "sync".to_string()));
            wait_for_queued_sync_request(&service);
            // Enqueued strictly after the synchronous request above.
            assert!(service.enqueue_update("n.md".to_string(), "later".to_string()));
            release.send(()).expect("release worker");
            earlier.join().expect("sync update thread");
        });
        service.flush();

        assert_eq!(
            service
                .snapshot()
                .note("n.md")
                .map(|note| note.text.as_str()),
            Some("later"),
            "a later async edit must not be overtaken by an earlier queued request"
        );
    }
}
