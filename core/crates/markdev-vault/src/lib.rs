//! Vault indexing: notes, the link graph, tags, and search.

pub mod graph;
pub mod ignore;
pub mod index;
pub mod note;
pub mod rename;
pub mod replace;
pub mod search;
pub mod service;

pub use graph::{Graph, GraphEdge, GraphNode, GraphQuery};
pub use ignore::{IgnoreEngine, IgnoreOptions, BASELINE_IGNORED_DIRS};
pub use index::{
    Backlink, OutgoingLink, Resolution, SearchHit, SkippedDirectoryStat, TagCount, UnlinkedMention,
    Vault, VaultScanLimits, VaultScanStatus, VaultSnapshot, DEFAULT_MAX_NOTE_BYTES,
    DEFAULT_MAX_VAULT_BYTES,
};
pub use note::{Heading, Note, NoteLinkKind, WikiLink};
pub use replace::{VaultReplaceOutcome, VaultReplaceRequest};
pub use search::{VaultSearchFileGroup, VaultSearchMatch, VaultSearchQuery, VaultSearchResponse};
pub use service::{BatchOutcome, UpdateOutcome, VaultService};
