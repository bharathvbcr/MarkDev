//! Opt-in Labs Geek `device_sync` session guard, certified snapshot verification,
//! HTTPS-only relay URL validation (outside loopback), and per-lane anti-rollback
//! watermark tracking.
//!
//! Local MarkDev is 100% free and offline-first: a vault never requires a
//! network connection or account. Cloud vault sync only activates when the user
//! explicitly opts in with a paired `gitpulse-relay` session holding the
//! `"device_sync"` entitlement.

use crate::auth::{
    check_id, frame_put_snapshot_body, sign_request, snapshot_get_uri, snapshots_list_uri,
    snapshots_put_uri, vault_lane_name, RelaySnapshotMeta, RequestHeaders, RequestTimestampClock,
};
use crate::cert::DeviceCertificate;
use crate::envelope::{open_envelope, seal_envelope, DeviceKeyPair, EnvelopeMeta};
use crate::error::{Result, SyncError};
use crate::snapshot::{
    decode_snapshot, encode_snapshot, pack_vault_incremental, VaultManifest, VaultSnapshot,
};
use ed25519_dalek::VerifyingKey;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

pub const DEVICE_SYNC_FEATURE: &str = "device_sync";

/// Configuration for an optional, user-enabled Labs Geek relay sync session.
#[derive(Debug, Clone)]
pub struct SyncSessionConfig {
    pub enabled: bool,
    pub relay_url: String,
    pub device_id: String,
    pub paired: bool,
    pub entitled_features: Vec<String>,
}

impl SyncSessionConfig {
    /// Default offline-first configuration: local MarkDev has sync disabled.
    pub fn offline_default() -> Self {
        Self {
            enabled: false,
            relay_url: String::new(),
            device_id: String::new(),
            paired: false,
            entitled_features: Vec::new(),
        }
    }
}

/// Validates that `relay_url` uses `https://`, permitting `http://` ONLY for
/// explicit loopback addresses (`localhost`, `127.0.0.1`, `[::1]`).
pub fn validate_relay_url(url: &str) -> Result<()> {
    if let Some(rest) = url.strip_prefix("https://") {
        let host = rest.split('/').next().unwrap_or("");
        if host.is_empty() || host.contains('@') || host.bytes().any(|b| b <= b' ') {
            return Err(SyncError::InvalidInput("relay_url"));
        }
        return Ok(());
    }
    if let Some(rest) = url.strip_prefix("http://") {
        let authority = rest.split('/').next().unwrap_or("");
        if authority.contains('@') || authority.bytes().any(|b| b <= b' ') {
            return Err(SyncError::InvalidInput("relay_url"));
        }
        let is_loopback = if let Some(after_v6) = authority.strip_prefix("[::1]") {
            after_v6.is_empty()
                || after_v6
                    .strip_prefix(':')
                    .is_some_and(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()))
        } else {
            let host = authority.split(':').next().unwrap_or("");
            host.eq_ignore_ascii_case("localhost") || host == "127.0.0.1"
        };
        if is_loopback {
            return Ok(());
        }
    }
    Err(SyncError::InvalidInput(
        "relay_url must use https:// (http:// only allowed on loopback)",
    ))
}

/// Persistent, fork-aware per-lane anti-rollback high-water mark.
///
/// Tracks the highest relay sequence seen AND the set of accepted snapshot IDs
/// so concurrent forks from the same known parent advance cleanly while replays
/// and rollbacks to unknown/stale snapshots are rejected.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaneWatermark {
    pub last_seq: i64,
    pub last_snapshot_id: Option<String>,
    #[serde(default)]
    pub known_snapshots: BTreeSet<String>,
}

impl LaneWatermark {
    pub fn new() -> Self {
        Self::default()
    }

    /// Loads a persisted watermark JSON file if present, or returns an empty watermark.
    pub fn load(path: &Path) -> Result<Self> {
        match std::fs::read(path) {
            Ok(bytes) => {
                serde_json::from_slice(&bytes).map_err(|_| SyncError::Malformed("watermark json"))
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::new()),
            Err(e) => Err(SyncError::Io(e)),
        }
    }

    /// Persists the watermark atomically via `DirHandle::write_file_atomic`.
    pub fn save_atomic(&self, path: &Path) -> Result<()> {
        let parent = path
            .parent()
            .ok_or(SyncError::InvalidInput("watermark path has no parent"))?;
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or(SyncError::InvalidInput("watermark filename"))?;
        let bytes =
            serde_json::to_vec(self).map_err(|_| SyncError::Malformed("serialize watermark"))?;
        let dir = crate::fs_safe::DirHandle::open_root(parent)?;
        dir.write_file_atomic(name, &bytes)
    }

    /// Advances the watermark after verifying that `seq` is strictly increasing,
    /// `snapshot_id` has not been seen before, and (once initialized) `parent_id`
    /// descends from a previously accepted snapshot in `known_snapshots` (allowing
    /// two devices to fork from the same parent without false rollback errors).
    pub fn advance(&mut self, seq: i64, snapshot: &VaultSnapshot) -> Result<()> {
        if seq <= self.last_seq {
            return Err(SyncError::RollbackDetected("relay seq did not advance"));
        }
        if self.known_snapshots.contains(&snapshot.snapshot_id) {
            return Err(SyncError::RollbackDetected("duplicate snapshot_id"));
        }
        if !self.known_snapshots.is_empty()
            && (snapshot.parent_id.is_empty()
                || !self.known_snapshots.contains(&snapshot.parent_id))
        {
            return Err(SyncError::RollbackDetected(
                "parent_id does not descend from any known snapshot",
            ));
        }
        self.last_seq = seq;
        self.last_snapshot_id = Some(snapshot.snapshot_id.clone());
        self.known_snapshots.insert(snapshot.snapshot_id.clone());
        Ok(())
    }
}

/// Prepared device-signed HTTP request ready to send to `gitpulse-relay`.
#[derive(Debug, Clone)]
pub struct SignedRelayRequest {
    pub method: &'static str,
    pub request_uri: String,
    pub headers: RequestHeaders,
    pub content_type: &'static str,
    pub body: Vec<u8>,
}

/// Guarded opt-in sync adapter bound to a paired device key pair.
pub struct VaultSyncAdapter {
    config: SyncSessionConfig,
    keys: DeviceKeyPair,
    clock: RequestTimestampClock,
}

impl VaultSyncAdapter {
    /// Creates an adapter after verifying explicit opt-in, device pairing,
    /// HTTPS-only relay URL (outside loopback), and Labs Geek `device_sync` entitlement.
    pub fn new(config: SyncSessionConfig, keys: DeviceKeyPair) -> Result<Self> {
        if !config.enabled {
            return Err(SyncError::SyncNotEnabled(
                "local MarkDev vault runs offline-first until sync is opted in",
            ));
        }
        if !config.paired {
            return Err(SyncError::SyncNotEnabled(
                "device is not paired with a gitpulse-relay account",
            ));
        }
        if !config
            .entitled_features
            .iter()
            .any(|f| f == DEVICE_SYNC_FEATURE)
        {
            return Err(SyncError::FeatureRequired(DEVICE_SYNC_FEATURE));
        }
        check_id(&config.device_id, "device_id")?;
        validate_relay_url(&config.relay_url)?;
        Ok(Self {
            config,
            keys,
            clock: RequestTimestampClock::new(),
        })
    }

    pub fn device_id(&self) -> &str {
        &self.config.device_id
    }

    pub fn keys(&self) -> &DeviceKeyPair {
        &self.keys
    }

    /// Packs, E2EE-seals (verifying every recipient's identity-signed certificate),
    /// frames, and Ed25519-signs a `PUT /v1/sync/markdev-<vault_id>/snapshots`
    /// request ready for `gitpulse-relay`.
    #[allow(clippy::too_many_arguments)]
    pub fn prepare_push(
        &self,
        vault_root: &Path,
        vault_id: &str,
        snapshot_id: &str,
        parent_id: &str,
        created_at_rfc3339: &str,
        parent_manifest: Option<&VaultManifest>,
        recipients: &[DeviceCertificate],
        identity_verifying_key: &VerifyingKey,
        revoked_device_ids: &[String],
        now_ms: i64,
    ) -> Result<(VaultSnapshot, SignedRelayRequest)> {
        let lane = vault_lane_name(vault_id)?;
        let snapshot = pack_vault_incremental(
            vault_root,
            vault_id,
            snapshot_id,
            parent_id,
            &self.config.device_id,
            parent_manifest,
        )?;
        let plaintext = encode_snapshot(&snapshot)?;
        let env_meta = EnvelopeMeta {
            lane,
            snapshot_id: snapshot_id.to_string(),
            parent_id: parent_id.to_string(),
        };
        let now_unix_secs = now_ms / 1000;
        let sealed = seal_envelope(
            &self.config.device_id,
            &self.keys,
            &env_meta,
            recipients,
            identity_verifying_key,
            now_unix_secs,
            revoked_device_ids,
            &plaintext,
        )?;
        let relay_meta = RelaySnapshotMeta {
            snapshot_id: snapshot_id.to_string(),
            parent_id: parent_id.to_string(),
            created_at: created_at_rfc3339.to_string(),
            size: sealed.len(),
            recipients: recipients.iter().map(|r| r.device_id.clone()).collect(),
        };
        let body = frame_put_snapshot_body(&relay_meta, &sealed)?;
        let uri = snapshots_put_uri(vault_id)?;
        let ts = self.clock.next(now_ms);
        let headers = sign_request(
            self.keys.signing_key(),
            &self.config.device_id,
            "PUT",
            &uri,
            ts,
            &body,
        )?;
        Ok((
            snapshot,
            SignedRelayRequest {
                method: "PUT",
                request_uri: uri,
                headers,
                content_type: "application/octet-stream",
                body,
            },
        ))
    }

    /// Builds a device-signed `GET /v1/sync/markdev-<vault_id>/snapshots?since=<seq>` request.
    pub fn prepare_list(
        &self,
        vault_id: &str,
        since_seq: i64,
        now_ms: i64,
    ) -> Result<SignedRelayRequest> {
        let uri = snapshots_list_uri(vault_id, since_seq)?;
        let ts = self.clock.next(now_ms);
        let headers = sign_request(
            self.keys.signing_key(),
            &self.config.device_id,
            "GET",
            &uri,
            ts,
            &[],
        )?;
        Ok(SignedRelayRequest {
            method: "GET",
            request_uri: uri,
            headers,
            content_type: "application/json",
            body: Vec::new(),
        })
    }

    /// Builds a device-signed `GET /v1/sync/markdev-<vault_id>/snapshots/<snapshot_id>` request.
    pub fn prepare_fetch(
        &self,
        vault_id: &str,
        snapshot_id: &str,
        now_ms: i64,
    ) -> Result<SignedRelayRequest> {
        let uri = snapshot_get_uri(vault_id, snapshot_id)?;
        let ts = self.clock.next(now_ms);
        let headers = sign_request(
            self.keys.signing_key(),
            &self.config.device_id,
            "GET",
            &uri,
            ts,
            &[],
        )?;
        Ok(SignedRelayRequest {
            method: "GET",
            request_uri: uri,
            headers,
            content_type: "application/json",
            body: Vec::new(),
        })
    }

    /// Verifies sender certificate, strict Ed25519 signature, key commitment,
    /// AEAD chunks, AND binds the outer request (`vault_id`, `expected_snapshot_id`,
    /// `expected_parent_id`), envelope header (`sender_device_id`, `lane`,
    /// `snapshot_id`, `parent_id`), inner [`VaultSnapshot`], and optional
    /// persistent [`LaneWatermark`] together.
    #[allow(clippy::too_many_arguments)]
    pub fn open_fetched_snapshot(
        &self,
        vault_id: &str,
        expected_snapshot_id: &str,
        expected_parent_id: Option<&str>,
        sealed_blob: &[u8],
        identity_verifying_key: &VerifyingKey,
        certified_devices: &BTreeMap<String, DeviceCertificate>,
        now_unix_secs: i64,
        revoked_device_ids: &[String],
        watermark: Option<(&mut LaneWatermark, i64)>,
    ) -> Result<VaultSnapshot> {
        let lane = vault_lane_name(vault_id)?;
        check_id(expected_snapshot_id, "expected_snapshot_id")?;
        let opened = open_envelope(
            sealed_blob,
            &lane,
            identity_verifying_key,
            certified_devices,
            now_unix_secs,
            revoked_device_ids,
            &self.config.device_id,
            &self.keys,
        )?;
        if opened.meta.snapshot_id != expected_snapshot_id {
            return Err(SyncError::RollbackDetected(
                "envelope snapshot_id does not match requested snapshot_id",
            ));
        }
        let snap = decode_snapshot(&opened.payload)?;
        if snap.vault_id != vault_id {
            return Err(SyncError::RollbackDetected(
                "inner vault_id does not match requested vault_id",
            ));
        }
        if snap.snapshot_id != opened.meta.snapshot_id {
            return Err(SyncError::RollbackDetected(
                "inner snapshot_id disagrees with signed envelope header",
            ));
        }
        if snap.parent_id != opened.meta.parent_id {
            return Err(SyncError::RollbackDetected(
                "inner parent_id disagrees with signed envelope header",
            ));
        }
        if snap.sender_device_id != opened.sender_device_id {
            return Err(SyncError::RollbackDetected(
                "inner sender_device_id disagrees with certified envelope sender",
            ));
        }
        if let Some(exp_parent) = expected_parent_id {
            if snap.parent_id != exp_parent {
                return Err(SyncError::RollbackDetected(
                    "snapshot parent_id does not match expected parent",
                ));
            }
        }
        if let Some((wm, relay_seq)) = watermark {
            wm.advance(relay_seq, &snap)?;
        }
        Ok(snap)
    }
}
