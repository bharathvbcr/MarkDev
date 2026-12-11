//! Incremental vault snapshot pack/unpack, deterministic Blake3 + SHA-256
//! manifest, hardened `.git`/symlink/path-traversal/casefold+NFC filtering,
//! 64 MiB cap enforcement, TOCTOU-free atomic writes, and conflict-safe
//! three-way merge / `O_EXCL` conflict-copy unpack.

use crate::auth::{check_id, hex_encode, MAX_BLOB_BYTES};
use crate::envelope::MAX_PLAINTEXT_BYTES;
use crate::error::{Result, SyncError};
use crate::fs_safe::{DirHandle, EntryKind};
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Component, Path};
use unicode_normalization::UnicodeNormalization;

/// Hard cap enforced on packed snapshot payloads (<= 64 MiB relay envelope cap).
pub const MAX_SNAPSHOT_PAYLOAD_BYTES: usize = MAX_PLAINTEXT_BYTES;
/// Maximum raw bytes summed across files in one snapshot.
pub const MAX_SNAPSHOT_RAW_BYTES: usize = MAX_BLOB_BYTES;
/// POSIX `NAME_MAX` per path segment.
const MAX_SEGMENT_BYTES: usize = 255;
/// Bounded suffix retries for `O_EXCL` conflict copy creation.
const MAX_CONFLICT_SUFFIX_RETRIES: u32 = 1024;

/// One deterministic file record inside [`VaultManifest`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManifestEntry {
    pub path: String,
    pub size: u64,
    pub blake3_hex: String,
    pub sha256_hex: String,
}

/// Deterministic content-addressed manifest of a MarkDev vault.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultManifest {
    pub version: u8,
    pub entries: Vec<ManifestEntry>,
    pub manifest_blake3: String,
    pub manifest_sha256: String,
}

/// Canonical collision key: Unicode NFC followed by lowercase casefolding.
/// Two paths with the same collision key clobber each other on macOS APFS or
/// Windows NTFS and are rejected.
pub(crate) fn path_collision_key(rel: &str) -> String {
    rel.nfc().collect::<String>().to_lowercase()
}

impl VaultManifest {
    pub fn empty() -> Self {
        Self::from_entries(Vec::new())
    }

    /// Builds a deterministic manifest by sorting entries by UTF-8 path and
    /// hashing the canonical sequence with both Blake3 and SHA-256.
    pub fn from_entries(mut entries: Vec<ManifestEntry>) -> Self {
        entries.sort_by(|a, b| a.path.cmp(&b.path));
        let mut b3 = blake3::Hasher::new();
        let mut s2 = Sha256::new();
        b3.update(b"markdev-vault-manifest/v1\0");
        s2.update(b"markdev-vault-manifest/v1\0");
        for e in &entries {
            let line = format!(
                "{}\0{}\0{}\0{}\n",
                e.path, e.size, e.blake3_hex, e.sha256_hex
            );
            b3.update(line.as_bytes());
            s2.update(line.as_bytes());
        }
        let manifest_blake3 = b3.finalize().to_hex().to_string();
        let manifest_sha256 = hex_encode(&s2.finalize());
        Self {
            version: 1,
            entries,
            manifest_blake3,
            manifest_sha256,
        }
    }

    pub fn by_path(&self) -> BTreeMap<&str, &ManifestEntry> {
        self.entries.iter().map(|e| (e.path.as_str(), e)).collect()
    }

    pub fn verify_digests(&self) -> Result<()> {
        if self.version != 1 {
            return Err(SyncError::Malformed("manifest version"));
        }
        let mut prev: Option<&str> = None;
        let mut seen_folded: BTreeSet<String> = BTreeSet::new();
        for entry in &self.entries {
            validate_vault_rel_path(&entry.path)?;
            if let Some(p) = prev {
                if entry.path.as_str() <= p {
                    return Err(SyncError::Malformed("manifest entries not strictly sorted"));
                }
            }
            let folded = path_collision_key(&entry.path);
            if !seen_folded.insert(folded) {
                return Err(SyncError::PathCollision(entry.path.clone()));
            }
            prev = Some(entry.path.as_str());
        }
        let recomputed = Self::from_entries(self.entries.clone());
        if recomputed.manifest_blake3 != self.manifest_blake3
            || recomputed.manifest_sha256 != self.manifest_sha256
        {
            return Err(SyncError::Malformed("manifest digest mismatch"));
        }
        Ok(())
    }
}

/// One changed or newly created file carried in an incremental snapshot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotFileDelta {
    pub path: String,
    pub blake3_hex: String,
    pub sha256_hex: String,
    /// Standard base64 of file bytes.
    pub content_b64: String,
}

/// Plaintext payload serialized inside an E2EE MarkDev vault envelope.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultSnapshot {
    pub version: u8,
    pub vault_id: String,
    pub snapshot_id: String,
    #[serde(default)]
    pub parent_id: String,
    pub sender_device_id: String,
    pub manifest: VaultManifest,
    pub upserted: Vec<SnapshotFileDelta>,
    pub deleted: Vec<String>,
}

/// Summary of what [`apply_snapshot_to_vault`] wrote, merged, deleted, or
/// preserved as conflict copies.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ApplyReport {
    pub written: Vec<String>,
    pub merged: Vec<String>,
    pub deleted: Vec<String>,
    pub conflicts: Vec<ConflictRecord>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConflictRecord {
    pub original_path: String,
    pub conflict_copy_path: String,
    pub remote_blake3: String,
}

/// One local vault file skipped during scanning because its name is unsyncable
/// cross-platform (e.g., contains `:`, Windows reserved name, trailing space/dot,
/// or collides under casefold+NFC), without aborting sync of valid notes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnsyncableEntry {
    pub path: String,
    pub reason: String,
}

/// Detailed result of scanning a local vault directory.
#[derive(Debug, Clone)]
pub struct ScanResult {
    pub manifest: VaultManifest,
    pub blobs: BTreeMap<String, Vec<u8>>,
    pub unsyncable: Vec<UnsyncableEntry>,
}

fn is_hfs_ignorable_char(c: char) -> bool {
    matches!(
        c as u32,
        0x00AD | 0x200C..=0x200F | 0x202A..=0x202E | 0x206A..=0x206F | 0xFEFF
    )
}

fn is_git_short_name(lower: &str) -> bool {
    let base = lower.split('.').next().unwrap_or(lower);
    base.strip_prefix("git~")
        .is_some_and(|rest| !rest.is_empty() && rest.bytes().all(|b| b.is_ascii_digit()))
}

fn is_windows_reserved_device_name(lower_trimmed: &str) -> bool {
    let stem = lower_trimmed.split('.').next().unwrap_or(lower_trimmed);
    matches!(
        stem,
        "con"
            | "conin$"
            | "conout$"
            | "prn"
            | "aux"
            | "nul"
            | "com1"
            | "com2"
            | "com3"
            | "com4"
            | "com5"
            | "com6"
            | "com7"
            | "com8"
            | "com9"
            | "com\u{00b9}"
            | "com\u{00b2}"
            | "com\u{00b3}"
            | "lpt1"
            | "lpt2"
            | "lpt3"
            | "lpt4"
            | "lpt5"
            | "lpt6"
            | "lpt7"
            | "lpt8"
            | "lpt9"
            | "lpt\u{00b9}"
            | "lpt\u{00b2}"
            | "lpt\u{00b3}"
    )
}

/// Returns true if a directory name aliases `.git` under case-insensitive APFS,
/// HFS+ ignorable-codepoint stripping, NTFS, or Windows 8.3 / trailing-dot rules.
fn is_git_alias_segment(seg: &str) -> bool {
    let stripped: String = seg.chars().filter(|c| !is_hfs_ignorable_char(*c)).collect();
    let trimmed = stripped.trim_end_matches(['.', ' ']).to_ascii_lowercase();
    trimmed == ".git" || is_git_short_name(&trimmed)
}

/// Validates a vault-relative path across macOS APFS/HFS+, Linux, and Windows NTFS:
/// - Forward-slash normalized, non-empty, no backslashes, `:`, NUL/control, or HFS+ ignorable code points
/// - Rejects absolute paths, drive prefixes, `.` and `..` traversal components
/// - Rejects `.git` in any case or alias (`.GIT`, `.Git`, `.git.`, `.git `, `GIT~1`, `.g\u{200c}it`, `.git::$INDEX_ALLOCATION`)
/// - Rejects trailing dots/spaces, Windows reserved device names (`CON`, `CONIN$`, `CONOUT$`, `NUL`, `AUX`, `PRN`, `COM1`–`9`, `COM¹`–`³`, `LPT1`–`9`, `LPT¹`–`³`), and segments > 255 bytes
pub fn validate_vault_rel_path(rel: &str) -> Result<()> {
    if rel.is_empty()
        || rel.starts_with('/')
        || rel.ends_with('/')
        || rel.contains('\\')
        || rel.contains(':')
        || rel.bytes().any(|b| b < 0x20 || b == 0x7f)
        || rel.chars().any(is_hfs_ignorable_char)
    {
        return Err(SyncError::PathTraversal(rel.to_string()));
    }
    let path = Path::new(rel);
    let mut segments = 0usize;
    for comp in path.components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg
                    .to_str()
                    .ok_or_else(|| SyncError::PathTraversal(rel.to_string()))?;
                if s.is_empty()
                    || s.len() > MAX_SEGMENT_BYTES
                    || s == "."
                    || s == ".."
                    || s.ends_with('.')
                    || s.ends_with(' ')
                    || is_git_alias_segment(s)
                {
                    return Err(SyncError::PathTraversal(rel.to_string()));
                }
                let lower_trimmed = s.trim_end_matches(['.', ' ']).to_ascii_lowercase();
                if is_windows_reserved_device_name(&lower_trimmed) {
                    return Err(SyncError::PathTraversal(rel.to_string()));
                }
                segments += 1;
            }
            Component::ParentDir
            | Component::RootDir
            | Component::Prefix(_)
            | Component::CurDir => {
                return Err(SyncError::PathTraversal(rel.to_string()));
            }
        }
    }
    if segments == 0 {
        return Err(SyncError::PathTraversal(rel.to_string()));
    }
    Ok(())
}

/// Scans a vault directory using TOCTOU-free `dirfd` listing (`fdopendir` +
/// `fstatat`) and bounded `O_NOFOLLOW | O_NONBLOCK` reads:
/// - Skips `.git` aliases and internal `.mdvs-tmp-*` files.
/// - Rejects symlinks fail-closed (`SyncError::SymlinkRejected`).
/// - Records unsyncable local filenames (`Meeting: notes.md`, `con.md`, case-pairs)
///   in [`ScanResult::unsyncable`] instead of aborting the whole vault push.
pub fn scan_vault_detailed(vault_root: &Path) -> Result<ScanResult> {
    let root_dir = DirHandle::open_root(vault_root)?;
    let mut entries = Vec::new();
    let mut blobs = BTreeMap::new();
    let mut unsyncable = Vec::new();
    let mut seen_folded: BTreeSet<String> = BTreeSet::new();
    let mut total_bytes = 0usize;
    walk_dir(
        "",
        &root_dir,
        &mut entries,
        &mut blobs,
        &mut unsyncable,
        &mut seen_folded,
        &mut total_bytes,
    )?;
    Ok(ScanResult {
        manifest: VaultManifest::from_entries(entries),
        blobs,
        unsyncable,
    })
}

/// Convenience wrapper returning `(manifest, blobs)` from [`scan_vault_detailed`].
pub fn scan_vault(vault_root: &Path) -> Result<(VaultManifest, BTreeMap<String, Vec<u8>>)> {
    let res = scan_vault_detailed(vault_root)?;
    Ok((res.manifest, res.blobs))
}

fn walk_dir(
    rel_prefix: &str,
    dir_handle: &DirHandle,
    entries: &mut Vec<ManifestEntry>,
    blobs: &mut BTreeMap<String, Vec<u8>>,
    unsyncable: &mut Vec<UnsyncableEntry>,
    seen_folded: &mut BTreeSet<String>,
    total_bytes: &mut usize,
) -> Result<()> {
    let children = dir_handle.list_entries()?;

    for child in children {
        let name = &child.name;
        if is_git_alias_segment(name) || name.starts_with(".mdvs-tmp-") {
            continue;
        }
        let rel_str = if rel_prefix.is_empty() {
            name.clone()
        } else {
            format!("{rel_prefix}/{name}")
        };
        match child.kind {
            EntryKind::Symlink => {
                return Err(SyncError::SymlinkRejected(rel_str));
            }
            EntryKind::Dir => {
                if let Err(err) = validate_vault_rel_path(&rel_str) {
                    unsyncable.push(UnsyncableEntry {
                        path: rel_str,
                        reason: err.to_string(),
                    });
                    continue;
                }
                let sub = dir_handle.walk_subdirs(&[name.as_str()], false)?;
                walk_dir(
                    &rel_str,
                    &sub,
                    entries,
                    blobs,
                    unsyncable,
                    seen_folded,
                    total_bytes,
                )?;
            }
            EntryKind::File => {
                if let Err(err) = validate_vault_rel_path(&rel_str) {
                    unsyncable.push(UnsyncableEntry {
                        path: rel_str,
                        reason: err.to_string(),
                    });
                    continue;
                }
                let folded = path_collision_key(&rel_str);
                if !seen_folded.insert(folded) {
                    unsyncable.push(UnsyncableEntry {
                        path: rel_str,
                        reason: "path collides under casefold + Unicode NFC".to_string(),
                    });
                    continue;
                }

                let remaining = MAX_SNAPSHOT_RAW_BYTES.saturating_sub(*total_bytes);
                let Some(data) = dir_handle.read_file_capped(name, remaining)? else {
                    continue;
                };
                *total_bytes = total_bytes.saturating_add(data.len());
                if *total_bytes > MAX_SNAPSHOT_RAW_BYTES {
                    return Err(SyncError::SizeCapExceeded {
                        limit: MAX_SNAPSHOT_RAW_BYTES,
                        actual: *total_bytes,
                    });
                }

                let b3 = blake3::hash(&data).to_hex().to_string();
                let s2 = hex_encode(&Sha256::digest(&data));
                entries.push(ManifestEntry {
                    path: rel_str.clone(),
                    size: data.len() as u64,
                    blake3_hex: b3,
                    sha256_hex: s2,
                });
                blobs.insert(rel_str, data);
            }
            EntryKind::Other => {
                // Skip special files (FIFOs, sockets, devices) without blocking.
                unsyncable.push(UnsyncableEntry {
                    path: rel_str,
                    reason: "non-regular filesystem object".to_string(),
                });
            }
        }
    }
    Ok(())
}

/// Packs an incremental vault snapshot against an optional `parent_manifest`.
pub fn pack_vault_incremental(
    vault_root: &Path,
    vault_id: &str,
    snapshot_id: &str,
    parent_id: &str,
    sender_device_id: &str,
    parent_manifest: Option<&VaultManifest>,
) -> Result<VaultSnapshot> {
    check_id(snapshot_id, "snapshot_id")?;
    if !parent_id.is_empty() {
        check_id(parent_id, "parent_id")?;
    }
    check_id(sender_device_id, "sender_device_id")?;
    crate::auth::vault_lane_name(vault_id)?;

    let (manifest, blobs) = scan_vault(vault_root)?;
    let parent_map = parent_manifest.map(VaultManifest::by_path);

    let mut upserted = Vec::new();
    for entry in &manifest.entries {
        let unchanged = parent_map
            .as_ref()
            .and_then(|m| m.get(entry.path.as_str()))
            .is_some_and(|prev| prev.blake3_hex == entry.blake3_hex && prev.size == entry.size);
        if !unchanged {
            let bytes = blobs
                .get(&entry.path)
                .ok_or(SyncError::Malformed("missing scanned file"))?;
            upserted.push(SnapshotFileDelta {
                path: entry.path.clone(),
                blake3_hex: entry.blake3_hex.clone(),
                sha256_hex: entry.sha256_hex.clone(),
                content_b64: STANDARD.encode(bytes),
            });
        }
    }

    let mut deleted = Vec::new();
    if let Some(pm) = parent_manifest {
        let current_paths: BTreeSet<&str> =
            manifest.entries.iter().map(|e| e.path.as_str()).collect();
        for old in &pm.entries {
            if !current_paths.contains(old.path.as_str()) {
                deleted.push(old.path.clone());
            }
        }
    }

    let snapshot = VaultSnapshot {
        version: 1,
        vault_id: vault_id.to_string(),
        snapshot_id: snapshot_id.to_string(),
        parent_id: parent_id.to_string(),
        sender_device_id: sender_device_id.to_string(),
        manifest,
        upserted,
        deleted,
    };

    let encoded_len = encode_snapshot(&snapshot)?.len();
    if encoded_len > MAX_SNAPSHOT_PAYLOAD_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_SNAPSHOT_PAYLOAD_BYTES,
            actual: encoded_len,
        });
    }
    Ok(snapshot)
}

/// Serializes a [`VaultSnapshot`] and enforces the 64 MiB cap.
pub fn encode_snapshot(snapshot: &VaultSnapshot) -> Result<Vec<u8>> {
    let bytes =
        serde_json::to_vec(snapshot).map_err(|_| SyncError::Malformed("serialize snapshot"))?;
    if bytes.len() > MAX_SNAPSHOT_PAYLOAD_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_SNAPSHOT_PAYLOAD_BYTES,
            actual: bytes.len(),
        });
    }
    Ok(bytes)
}

/// Deserializes and validates a [`VaultSnapshot`]: checks 64 MiB cap, manifest
/// digest integrity, path safety (no traversal / `.git` aliases / Windows
/// reserved names), casefold+NFC uniqueness, duplicate-delta rejection, and
/// per-delta Blake3 & SHA-256 hashes.
pub fn decode_snapshot(bytes: &[u8]) -> Result<VaultSnapshot> {
    if bytes.len() > MAX_SNAPSHOT_PAYLOAD_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_SNAPSHOT_PAYLOAD_BYTES,
            actual: bytes.len(),
        });
    }
    let snap: VaultSnapshot =
        serde_json::from_slice(bytes).map_err(|_| SyncError::Malformed("snapshot json"))?;
    if snap.version != 1 {
        return Err(SyncError::Malformed("snapshot version"));
    }
    snap.manifest.verify_digests()?;

    let manifest_map = snap.manifest.by_path();
    let manifest_folded: BTreeSet<String> = snap
        .manifest
        .entries
        .iter()
        .map(|e| path_collision_key(&e.path))
        .collect();
    let mut seen_deleted: BTreeSet<String> = BTreeSet::new();
    for del in &snap.deleted {
        validate_vault_rel_path(del)?;
        let folded = path_collision_key(del);
        if !seen_deleted.insert(folded.clone()) {
            return Err(SyncError::PathCollision(del.clone()));
        }
        if manifest_folded.contains(&folded) {
            return Err(SyncError::Malformed(
                "path listed in both deleted and manifest",
            ));
        }
    }
    let mut seen_upserted: BTreeSet<String> = BTreeSet::new();
    for delta in &snap.upserted {
        validate_vault_rel_path(&delta.path)?;
        let folded = path_collision_key(&delta.path);
        if !seen_upserted.insert(folded) {
            return Err(SyncError::PathCollision(delta.path.clone()));
        }
        let decoded = STANDARD
            .decode(&delta.content_b64)
            .map_err(|_| SyncError::Malformed("delta base64"))?;
        let b3 = blake3::hash(&decoded).to_hex().to_string();
        let s2 = hex_encode(&Sha256::digest(&decoded));
        if b3 != delta.blake3_hex || s2 != delta.sha256_hex {
            return Err(SyncError::Malformed("delta hash mismatch"));
        }
        let Some(entry) = manifest_map.get(delta.path.as_str()) else {
            return Err(SyncError::Malformed("delta absent from manifest"));
        };
        if entry.blake3_hex != b3 || entry.sha256_hex != s2 || entry.size != decoded.len() as u64 {
            return Err(SyncError::Malformed("delta disagrees with manifest"));
        }
    }
    Ok(snap)
}

fn truncate_utf8_bytes(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// Deterministic conflict copy filename preserving extension, UTF-8 safe
/// (never panics on short/non-ASCII inputs), bounded under `NAME_MAX` (255 bytes),
/// and supporting an optional collision disambiguation suffix (`-1`, `-2`, ...).
pub fn conflict_copy_path_with_suffix(
    original_rel: &str,
    sender_device_id: &str,
    remote_blake3: &str,
    suffix: Option<u32>,
) -> String {
    let short_hash: String = remote_blake3
        .chars()
        .filter(|c| c.is_ascii_hexdigit())
        .take(8)
        .collect();
    let short_hash = if short_hash.is_empty() {
        "00000000".to_string()
    } else {
        short_hash
    };
    let clean_sender: String = sender_device_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .take(24)
        .collect();
    let suffix_part = suffix.map(|n| format!("-{n}")).unwrap_or_default();
    let tag = if clean_sender.is_empty() {
        format!("conflict-{short_hash}{suffix_part}")
    } else {
        format!("conflict-{clean_sender}-{short_hash}{suffix_part}")
    };
    match original_rel.rsplit_once('/') {
        Some((dir, file)) => format!("{dir}/{}", append_tag_to_filename(file, &tag)),
        None => append_tag_to_filename(original_rel, &tag),
    }
}

/// Base conflict copy filename (`suffix = None`).
pub fn conflict_copy_path(
    original_rel: &str,
    sender_device_id: &str,
    remote_blake3: &str,
) -> String {
    conflict_copy_path_with_suffix(original_rel, sender_device_id, remote_blake3, None)
}

fn append_tag_to_filename(file: &str, tag: &str) -> String {
    match file.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() && !ext.is_empty() => {
            let ext_trimmed = truncate_utf8_bytes(ext, 32);
            let overhead = 1 + tag.len() + 1 + ext_trimmed.len();
            let max_stem = MAX_SEGMENT_BYTES.saturating_sub(overhead).max(1);
            let safe_stem = truncate_utf8_bytes(stem, max_stem).trim_end_matches(['.', ' ']);
            let safe_stem = if safe_stem.is_empty() {
                "note"
            } else {
                safe_stem
            };
            format!("{safe_stem}.{tag}.{ext_trimmed}")
        }
        _ => {
            let overhead = 1 + tag.len();
            let max_stem = MAX_SEGMENT_BYTES.saturating_sub(overhead).max(1);
            let safe_stem = truncate_utf8_bytes(file, max_stem).trim_end_matches(['.', ' ']);
            let safe_stem = if safe_stem.is_empty() {
                "note"
            } else {
                safe_stem
            };
            format!("{safe_stem}.{tag}")
        }
    }
}

/// Attempts a clean, conflict-free three-way line merge when `base`, `local`,
/// and `remote` are valid UTF-8 and their changed spans relative to `base` do
/// not overlap. Returns `None` if both sides modified overlapping lines.
pub fn try_three_way_merge(base: &str, local: &str, remote: &str) -> Option<String> {
    if local == remote {
        return Some(local.to_string());
    }
    if local == base {
        return Some(remote.to_string());
    }
    if remote == base {
        return Some(local.to_string());
    }
    let base_lines: Vec<&str> = base.split_inclusive('\n').collect();
    let local_lines: Vec<&str> = local.split_inclusive('\n').collect();
    let remote_lines: Vec<&str> = remote.split_inclusive('\n').collect();

    let (l_start, l_end, l_rep) = single_changed_span(&base_lines, &local_lines);
    let (r_start, r_end, r_rep) = single_changed_span(&base_lines, &remote_lines);

    if l_end <= r_start && !(l_start == l_end && r_start == r_end && l_start == r_start) {
        let mut out = String::new();
        for s in &base_lines[..l_start] {
            out.push_str(s);
        }
        for s in l_rep {
            out.push_str(s);
        }
        for s in &base_lines[l_end..r_start] {
            out.push_str(s);
        }
        for s in r_rep {
            out.push_str(s);
        }
        for s in &base_lines[r_end..] {
            out.push_str(s);
        }
        return Some(out);
    }
    if r_end <= l_start && !(l_start == l_end && r_start == r_end && l_start == r_start) {
        let mut out = String::new();
        for s in &base_lines[..r_start] {
            out.push_str(s);
        }
        for s in r_rep {
            out.push_str(s);
        }
        for s in &base_lines[r_end..l_start] {
            out.push_str(s);
        }
        for s in l_rep {
            out.push_str(s);
        }
        for s in &base_lines[l_end..] {
            out.push_str(s);
        }
        return Some(out);
    }
    None
}

fn single_changed_span<'a>(base: &[&str], target: &'a [&'a str]) -> (usize, usize, &'a [&'a str]) {
    let mut prefix = 0usize;
    while prefix < base.len() && prefix < target.len() && base[prefix] == target[prefix] {
        prefix += 1;
    }
    let mut b_end = base.len();
    let mut t_end = target.len();
    while b_end > prefix && t_end > prefix && base[b_end - 1] == target[t_end - 1] {
        b_end -= 1;
        t_end -= 1;
    }
    (prefix, b_end, &target[prefix..t_end])
}

fn split_rel_path(rel: &str) -> Result<(Vec<&str>, &str)> {
    validate_vault_rel_path(rel)?;
    let mut parts: Vec<&str> = rel.split('/').collect();
    let file = parts
        .pop()
        .ok_or_else(|| SyncError::PathTraversal(rel.to_string()))?;
    Ok((parts, file))
}

struct PreparedDelta {
    path: String,
    blake3_hex: String,
    remote_bytes: Vec<u8>,
}

/// Applies an authenticated [`VaultSnapshot`] to `vault_root` safely:
/// - Phase 1 (Pre-validation, zero disk mutation): validates manifest,
///   casefold+NFC uniqueness, duplicate deltas, path safety, and decodes/verifies
///   every delta hash BEFORE touching the filesystem.
/// - Phase 2 (TOCTOU-free `dirfd` + `O_NOFOLLOW` atomic writes):
///   - Unchanged local files are replaced atomically (`temp + fsync + renameat`).
///   - Concurrent non-overlapping UTF-8 edits are cleanly 3-way merged and written atomically.
///   - Overlapping concurrent edits keep the local note untouched and write a
///     conflict copy via `create_new` (`O_EXCL | O_NOFOLLOW`), appending `-1`, `-2`...
///     on collision so an existing conflict copy is NEVER overwritten.
///   - If any I/O error occurs mid-apply, returns [`SyncError::ApplyPartial`]
///     carrying the exact partial [`ApplyReport`] alongside the underlying error.
pub fn apply_snapshot_to_vault(
    vault_root: &Path,
    snapshot: &VaultSnapshot,
    base_manifest: Option<&VaultManifest>,
    base_contents: Option<&BTreeMap<String, Vec<u8>>>,
) -> Result<ApplyReport> {
    // Phase 1: pre-validate everything before mutating disk.
    snapshot.manifest.verify_digests()?;
    let root_dir = DirHandle::open_root(vault_root)?;

    let mut seen_upserted: BTreeSet<String> = BTreeSet::new();
    let mut prepared: Vec<PreparedDelta> = Vec::with_capacity(snapshot.upserted.len());
    for delta in &snapshot.upserted {
        validate_vault_rel_path(&delta.path)?;
        let folded = path_collision_key(&delta.path);
        if !seen_upserted.insert(folded) {
            return Err(SyncError::PathCollision(delta.path.clone()));
        }
        let remote_bytes = STANDARD
            .decode(&delta.content_b64)
            .map_err(|_| SyncError::Malformed("delta base64"))?;
        let remote_b3 = blake3::hash(&remote_bytes).to_hex().to_string();
        if remote_b3 != delta.blake3_hex {
            return Err(SyncError::Malformed("delta blake3 mismatch"));
        }
        prepared.push(PreparedDelta {
            path: delta.path.clone(),
            blake3_hex: delta.blake3_hex.clone(),
            remote_bytes,
        });
    }

    let mut seen_deleted: BTreeSet<String> = BTreeSet::new();
    for del_rel in &snapshot.deleted {
        validate_vault_rel_path(del_rel)?;
        let folded = path_collision_key(del_rel);
        if !seen_deleted.insert(folded) {
            return Err(SyncError::PathCollision(del_rel.clone()));
        }
    }

    // Phase 2: apply through verified O_NOFOLLOW dirfds, returning ApplyPartial on mid-apply error.
    let base_map = base_manifest.map(VaultManifest::by_path);
    let mut report = ApplyReport::default();

    let mut apply_step = || -> Result<()> {
        for delta in &prepared {
            let (dir_segs, file_name) = split_rel_path(&delta.path)?;
            let parent_dir = root_dir.walk_subdirs(&dir_segs, true)?;
            let existing = parent_dir.read_file_capped(file_name, MAX_SNAPSHOT_RAW_BYTES)?;

            if let Some(local_bytes) = existing {
                let local_b3 = blake3::hash(&local_bytes).to_hex().to_string();
                if local_b3 == delta.blake3_hex {
                    continue;
                }
                let base_b3 = base_map
                    .as_ref()
                    .and_then(|m| m.get(delta.path.as_str()))
                    .map(|e| e.blake3_hex.as_str());
                let local_changed = base_b3 != Some(local_b3.as_str());
                if !local_changed {
                    parent_dir.write_file_atomic(file_name, &delta.remote_bytes)?;
                    report.written.push(delta.path.clone());
                } else {
                    let merged =
                        base_contents
                            .and_then(|map| map.get(&delta.path))
                            .and_then(|base_raw| {
                                let base_str = std::str::from_utf8(base_raw).ok()?;
                                let local_str = std::str::from_utf8(&local_bytes).ok()?;
                                let remote_str = std::str::from_utf8(&delta.remote_bytes).ok()?;
                                try_three_way_merge(base_str, local_str, remote_str)
                            });
                    if let Some(merged_text) = merged {
                        parent_dir.write_file_atomic(file_name, merged_text.as_bytes())?;
                        report.merged.push(delta.path.clone());
                    } else {
                        let copy_rel = write_unique_conflict_copy(
                            &parent_dir,
                            &delta.path,
                            &snapshot.sender_device_id,
                            &delta.blake3_hex,
                            &delta.remote_bytes,
                        )?;
                        report.conflicts.push(ConflictRecord {
                            original_path: delta.path.clone(),
                            conflict_copy_path: copy_rel,
                            remote_blake3: delta.blake3_hex.clone(),
                        });
                    }
                }
            } else {
                parent_dir.write_file_atomic(file_name, &delta.remote_bytes)?;
                report.written.push(delta.path.clone());
            }
        }

        for del_rel in &snapshot.deleted {
            let (dir_segs, file_name) = split_rel_path(del_rel)?;
            let parent_dir = match root_dir.walk_subdirs(&dir_segs, false) {
                Ok(d) => d,
                Err(SyncError::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => continue,
                Err(e) => return Err(e),
            };
            let Some(local_bytes) =
                parent_dir.read_file_capped(file_name, MAX_SNAPSHOT_RAW_BYTES)?
            else {
                continue;
            };
            let local_b3 = blake3::hash(&local_bytes).to_hex().to_string();
            let base_b3 = base_map
                .as_ref()
                .and_then(|m| m.get(del_rel.as_str()))
                .map(|e| e.blake3_hex.as_str());
            if base_b3 == Some(local_b3.as_str()) && parent_dir.unlink_regular_file(file_name)? {
                report.deleted.push(del_rel.clone());
            }
        }
        Ok(())
    };

    match apply_step() {
        Ok(()) => Ok(report),
        Err(cause) => {
            let mutated = !report.written.is_empty()
                || !report.merged.is_empty()
                || !report.deleted.is_empty()
                || !report.conflicts.is_empty();
            if mutated {
                Err(SyncError::ApplyPartial {
                    report: Box::new(report),
                    cause: Box::new(cause),
                })
            } else {
                Err(cause)
            }
        }
    }
}

/// Writes a conflict copy via `create_new` (`O_EXCL | O_NOFOLLOW`), retrying
/// with `-1`, `-2`, ... if the base conflict filename already exists.
fn write_unique_conflict_copy(
    parent_dir: &DirHandle,
    original_rel: &str,
    sender_device_id: &str,
    remote_blake3: &str,
    remote_bytes: &[u8],
) -> Result<String> {
    for attempt in 0..=MAX_CONFLICT_SUFFIX_RETRIES {
        let suffix = if attempt == 0 { None } else { Some(attempt) };
        let candidate_rel =
            conflict_copy_path_with_suffix(original_rel, sender_device_id, remote_blake3, suffix);
        validate_vault_rel_path(&candidate_rel)?;
        let (_, candidate_file) = split_rel_path(&candidate_rel)?;
        if parent_dir.write_file_create_new(candidate_file, remote_bytes)? {
            return Ok(candidate_rel);
        }
    }
    Err(SyncError::PathCollision(format!(
        "exhausted conflict copy suffixes for {original_rel}"
    )))
}
