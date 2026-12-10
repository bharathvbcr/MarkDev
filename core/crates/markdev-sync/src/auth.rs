//! Exact `gitpulse-relay` Ed25519 device-signed request header builder and
//! `/v1/sync/markdev-<vault_id>/snapshots` wire-frame helpers.
//!
//! Canonical signing input verified by `gitpulse-relay/internal/server/deviceauth.go`:
//! ```text
//! method "\n" request-URI "\n" timestamp_ms "\n" hex(sha256(body))
//! ```

use crate::error::{Result, SyncError};
use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::sync::atomic::{AtomicI64, Ordering};

pub const DEVICE_HEADER: &str = "X-GitPulse-Device";
pub const TIMESTAMP_HEADER: &str = "X-GitPulse-Timestamp";
pub const SIGNATURE_HEADER: &str = "X-GitPulse-Signature";

/// Relay per-snapshot ciphertext blob cap (`DefaultMaxBlobBytes = 64 << 20`).
pub const MAX_BLOB_BYTES: usize = 64 << 20;
/// Relay length-prefixed JSON envelope metadata cap (`maxEnvelope = 4 << 10`).
pub const MAX_ENVELOPE_META_BYTES: usize = 4 << 10;
/// Relay maximum recipients per snapshot (`MaxActiveDevices = 20`).
pub const MAX_RECIPIENTS: usize = 20;

pub fn check_id(id: &str, what: &'static str) -> Result<()> {
    let ok = !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'));
    if ok {
        Ok(())
    } else {
        Err(SyncError::InvalidInput(what))
    }
}

pub fn check_lane(lane: &str) -> Result<()> {
    let mut bytes = lane.bytes();
    let first_ok = bytes
        .next()
        .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit());
    let rest_ok = bytes
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_' | b'-'));
    if first_ok && rest_ok && lane.len() <= 64 {
        Ok(())
    } else {
        Err(SyncError::InvalidInput("lane"))
    }
}

/// Builds the canonical MarkDev sync lane name `markdev-<vault_id>`.
pub fn vault_lane_name(vault_id: &str) -> Result<String> {
    if vault_id.is_empty() {
        return Err(SyncError::InvalidInput("vault_id"));
    }
    let lane = format!("markdev-{vault_id}");
    check_lane(&lane)?;
    Ok(lane)
}

/// Exact relay URI for `PUT /v1/sync/markdev-<vault_id>/snapshots`.
pub fn snapshots_put_uri(vault_id: &str) -> Result<String> {
    let lane = vault_lane_name(vault_id)?;
    Ok(format!("/v1/sync/{lane}/snapshots"))
}

/// Exact relay URI for `GET /v1/sync/markdev-<vault_id>/snapshots?since=<seq>`.
pub fn snapshots_list_uri(vault_id: &str, since_seq: i64) -> Result<String> {
    if since_seq < 0 {
        return Err(SyncError::InvalidInput("since_seq"));
    }
    let lane = vault_lane_name(vault_id)?;
    Ok(format!("/v1/sync/{lane}/snapshots?since={since_seq}"))
}

/// Exact relay URI for `GET /v1/sync/markdev-<vault_id>/snapshots/<snapshot_id>`.
pub fn snapshot_get_uri(vault_id: &str, snapshot_id: &str) -> Result<String> {
    let lane = vault_lane_name(vault_id)?;
    check_id(snapshot_id, "snapshot_id")?;
    Ok(format!("/v1/sync/{lane}/snapshots/{snapshot_id}"))
}

pub(crate) fn hex_encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(char::from(DIGITS[usize::from(b >> 4)]));
        out.push(char::from(DIGITS[usize::from(b & 0x0f)]));
    }
    out
}

/// Builds the exact canonical message signed by `X-GitPulse-Signature`:
/// `method "\n" request_uri "\n" timestamp_ms "\n" hex(sha256(body))`.
pub fn signing_message(
    method: &str,
    request_uri: &str,
    timestamp_ms: i64,
    body: &[u8],
) -> Result<Vec<u8>> {
    if method.is_empty() || !method.bytes().all(|b| b.is_ascii_uppercase()) {
        return Err(SyncError::InvalidInput("HTTP method"));
    }
    if !request_uri.starts_with('/') || request_uri.bytes().any(|b| b <= b' ' || b == 0x7f) {
        return Err(SyncError::InvalidInput("request_uri"));
    }
    if timestamp_ms < 0 {
        return Err(SyncError::InvalidInput("timestamp_ms"));
    }
    let body_hash = hex_encode(&Sha256::digest(body));
    Ok(format!("{method}\n{request_uri}\n{timestamp_ms}\n{body_hash}").into_bytes())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RequestHeaders {
    pub device_id: String,
    pub timestamp_ms: i64,
    pub signature_b64: String,
}

impl RequestHeaders {
    pub fn pairs(&self) -> [(&'static str, String); 3] {
        [
            (DEVICE_HEADER, self.device_id.clone()),
            (TIMESTAMP_HEADER, self.timestamp_ms.to_string()),
            (SIGNATURE_HEADER, self.signature_b64.clone()),
        ]
    }
}

/// Signs an HTTP request for `gitpulse-relay` using the device's Ed25519 key.
pub fn sign_request(
    signing_key: &SigningKey,
    device_id: &str,
    method: &str,
    request_uri: &str,
    timestamp_ms: i64,
    body: &[u8],
) -> Result<RequestHeaders> {
    check_id(device_id, "device_id")?;
    let message = signing_message(method, request_uri, timestamp_ms, body)?;
    let sig = signing_key.sign(&message);
    Ok(RequestHeaders {
        device_id: device_id.to_string(),
        timestamp_ms,
        signature_b64: STANDARD.encode(sig.to_bytes()),
    })
}

/// Verifies a `gitpulse-relay` Ed25519 request signature.
pub fn verify_request(
    verifying_key: &VerifyingKey,
    method: &str,
    request_uri: &str,
    timestamp_ms: i64,
    body: &[u8],
    signature_b64: &str,
) -> Result<()> {
    let raw = STANDARD
        .decode(signature_b64)
        .map_err(|_| SyncError::Malformed("signature base64"))?;
    let bytes: [u8; 64] = raw
        .try_into()
        .map_err(|_| SyncError::Malformed("signature length"))?;
    let message = signing_message(method, request_uri, timestamp_ms, body)?;
    verifying_key
        .verify_strict(&message, &Signature::from_bytes(&bytes))
        .map_err(|_| SyncError::SignatureInvalid("relay request signature"))
}

/// Monotonic millisecond timestamp generator so rapid requests never collide in
/// the relay's signature replay cache.
#[derive(Debug, Default)]
pub struct RequestTimestampClock {
    last_ms: AtomicI64,
}

impl RequestTimestampClock {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn next(&self, now_ms: i64) -> i64 {
        let mut last = self.last_ms.load(Ordering::Relaxed);
        loop {
            let next = now_ms.max(last.saturating_add(1));
            match self.last_ms.compare_exchange_weak(
                last,
                next,
                Ordering::SeqCst,
                Ordering::Relaxed,
            ) {
                Ok(_) => return next,
                Err(seen) => last = seen,
            }
        }
    }
}

/// Relay JSON metadata header prefixed to `PUT /v1/sync/{lane}/snapshots`.
/// Matches `gitpulse-relay/internal/server/sync.go::envelopeJSON`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RelaySnapshotMeta {
    pub snapshot_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub parent_id: String,
    pub created_at: String,
    pub size: usize,
    pub recipients: Vec<String>,
}

/// Frames `u32be(len(meta_json)) || meta_json || sealed_blob` for
/// `PUT /v1/sync/markdev-<vault_id>/snapshots`, enforcing the relay's 64 MiB
/// blob cap and 4 KiB metadata cap.
pub fn frame_put_snapshot_body(meta: &RelaySnapshotMeta, sealed_blob: &[u8]) -> Result<Vec<u8>> {
    check_id(&meta.snapshot_id, "snapshot_id")?;
    if !meta.parent_id.is_empty() {
        check_id(&meta.parent_id, "parent_id")?;
    }
    if sealed_blob.is_empty() {
        return Err(SyncError::InvalidInput("empty sealed blob"));
    }
    if sealed_blob.len() > MAX_BLOB_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_BLOB_BYTES,
            actual: sealed_blob.len(),
        });
    }
    if meta.size != sealed_blob.len() {
        return Err(SyncError::InvalidInput(
            "meta.size must equal sealed_blob.len()",
        ));
    }
    if meta.recipients.is_empty() || meta.recipients.len() > MAX_RECIPIENTS {
        return Err(SyncError::InvalidInput("recipients count"));
    }
    for (i, id) in meta.recipients.iter().enumerate() {
        check_id(id, "recipient device_id")?;
        if meta.recipients[..i].iter().any(|prev| prev == id) {
            return Err(SyncError::InvalidInput("duplicate recipient"));
        }
    }

    let meta_json =
        serde_json::to_vec(meta).map_err(|_| SyncError::Malformed("serialize snapshot meta"))?;
    if meta_json.is_empty() || meta_json.len() > MAX_ENVELOPE_META_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_ENVELOPE_META_BYTES,
            actual: meta_json.len(),
        });
    }

    let mut body = Vec::with_capacity(4 + meta_json.len() + sealed_blob.len());
    body.extend_from_slice(&(meta_json.len() as u32).to_be_bytes());
    body.extend_from_slice(&meta_json);
    body.extend_from_slice(sealed_blob);
    Ok(body)
}

/// Parses a `PUT /v1/sync/{lane}/snapshots` wire frame back into `(meta, sealed_blob)`.
pub fn parse_put_snapshot_body(body: &[u8]) -> Result<(RelaySnapshotMeta, &[u8])> {
    if body.len() < 4 {
        return Err(SyncError::Malformed("short put snapshot frame"));
    }
    let meta_len = u32::from_be_bytes([body[0], body[1], body[2], body[3]]) as usize;
    if meta_len == 0 || meta_len > MAX_ENVELOPE_META_BYTES {
        return Err(SyncError::Malformed("envelope meta length out of bounds"));
    }
    let meta_end = 4usize
        .checked_add(meta_len)
        .ok_or(SyncError::Malformed("meta length overflow"))?;
    let meta_slice = body
        .get(4..meta_end)
        .ok_or(SyncError::Malformed("truncated envelope meta"))?;
    let sealed = body
        .get(meta_end..)
        .ok_or(SyncError::Malformed("truncated sealed blob"))?;
    if sealed.len() > MAX_BLOB_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_BLOB_BYTES,
            actual: sealed.len(),
        });
    }
    let meta: RelaySnapshotMeta = serde_json::from_slice(meta_slice)
        .map_err(|_| SyncError::Malformed("envelope meta json"))?;
    if sealed.is_empty() || meta.size != sealed.len() {
        return Err(SyncError::Malformed("meta size mismatch"));
    }
    Ok((meta, sealed))
}
