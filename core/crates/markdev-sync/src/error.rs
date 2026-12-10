//! Typed errors for `markdev-sync`.

use crate::snapshot::ApplyReport;
use std::fmt;

pub type Result<T> = std::result::Result<T, SyncError>;

#[derive(Debug)]
pub enum SyncError {
    /// Sync is strictly opt-in; local MarkDev vaults never require an account.
    SyncNotEnabled(&'static str),
    /// The paired relay account does not hold the required feature entitlement.
    FeatureRequired(&'static str),
    /// Invalid identifier, lane name, HTTP method, URI, or parameter.
    InvalidInput(&'static str),
    /// A path attempted traversal (`..`), absolute root, `.git` (any case/alias),
    /// Windows reserved device name, or forbidden characters.
    PathTraversal(String),
    /// Two paths in a manifest or snapshot collide under casefold + Unicode NFC,
    /// or a duplicate delta was supplied.
    PathCollision(String),
    /// A symlink was encountered inside the vault or target directory.
    SymlinkRejected(String),
    /// Snapshot or envelope exceeded the 64 MiB relay cap.
    SizeCapExceeded { limit: usize, actual: usize },
    /// Wire envelope, header, or manifest was structurally invalid.
    Malformed(&'static str),
    /// Device certificate is invalid, expired, revoked, or does not match sender.
    CertificateInvalid(&'static str),
    /// Snapshot ID, parent chain, vault ID, or lane sequence indicates replay/rollback.
    RollbackDetected(&'static str),
    /// Ed25519 signature did not verify (strict check).
    SignatureInvalid(&'static str),
    /// AEAD decryption, key commitment, or key unwrapping failed.
    DecryptFailed(&'static str),
    /// Recipient device is not listed in the sealed envelope.
    NotARecipient,
    /// OS random generator failed.
    RandomFailed,
    /// Partial apply failure: carries the exact mutations already applied plus the cause.
    ApplyPartial {
        report: Box<ApplyReport>,
        cause: Box<SyncError>,
    },
    /// Filesystem I/O failure.
    Io(std::io::Error),
}

impl fmt::Display for SyncError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::SyncNotEnabled(reason) => write!(f, "vault sync is not enabled: {reason}"),
            Self::FeatureRequired(feat) => {
                write!(f, "paired Labs session requires entitlement '{feat}'")
            }
            Self::InvalidInput(what) => write!(f, "invalid input: {what}"),
            Self::PathTraversal(p) => write!(f, "unsafe vault path rejected: {p}"),
            Self::PathCollision(p) => write!(f, "colliding or duplicate vault path rejected: {p}"),
            Self::SymlinkRejected(p) => write!(f, "symlink rejected during vault sync: {p}"),
            Self::SizeCapExceeded { limit, actual } => {
                write!(
                    f,
                    "vault snapshot exceeds {limit}-byte cap ({actual} bytes)"
                )
            }
            Self::Malformed(what) => write!(f, "malformed sync payload: {what}"),
            Self::CertificateInvalid(what) => write!(f, "device certificate rejected: {what}"),
            Self::RollbackDetected(what) => {
                write!(f, "snapshot rollback or mismatch detected: {what}")
            }
            Self::SignatureInvalid(what) => write!(f, "signature verification failed: {what}"),
            Self::DecryptFailed(what) => write!(f, "decryption failed: {what}"),
            Self::NotARecipient => write!(f, "this device is not a recipient of the envelope"),
            Self::RandomFailed => write!(f, "operating system randomness unavailable"),
            Self::ApplyPartial { report, cause } => write!(
                f,
                "partial apply failure after {} writes / {} merges / {} conflicts: {cause}",
                report.written.len(),
                report.merged.len(),
                report.conflicts.len()
            ),
            Self::Io(err) => write!(f, "i/o error: {err}"),
        }
    }
}

impl std::error::Error for SyncError {}

impl From<std::io::Error> for SyncError {
    fn from(value: std::io::Error) -> Self {
        Self::Io(value)
    }
}
