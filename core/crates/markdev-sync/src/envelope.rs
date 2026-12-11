//! Key-committing AEAD encrypted vault snapshot envelope (ChaCha20-Poly1305
//! chunked AEAD + X25519/HKDF-SHA256 per-recipient key wrapping + Ed25519
//! strict-verified signed header + identity-certified devices).
//!
//! ```text
//! header:
//!   "MDVS" | version=1 u8
//!   sender_device_id  u8 len + utf8       (<= 64)
//!   lane              u8 len + utf8       (<= 64, "markdev-<vault_id>")
//!   snapshot_id       u8 len + utf8       (<= 64)
//!   parent_id         u8 len + utf8       (<= 64, empty = none)
//!   plaintext_len u64 | chunk_count u32
//!   key_commitment [32]      SHA-256("markdev-sync/v1/key-commit\0" || content_key)
//!   ciphertext_sha256 [32]
//!   recipient_count u8 (1..=20), then per recipient:
//!     device_id u8 len + utf8 | ephemeral_x25519_pub [32] | wrapped_key [48]
//! header_signature [64]    Ed25519 (verify_strict) over DOMAIN_HEADER || header bytes
//! ciphertext               chunk_count ChaCha20-Poly1305 chunks (1 MiB plaintext each)
//! ```

use crate::auth::{check_id, check_lane, MAX_BLOB_BYTES, MAX_RECIPIENTS};
use crate::cert::DeviceCertificate;
use crate::error::{Result, SyncError};
use chacha20poly1305::{AeadInOut, ChaCha20Poly1305, Key, KeyInit, Nonce};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use hkdf::Hkdf;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fmt;
use x25519_dalek::{x25519, X25519_BASEPOINT_BYTES};
use zeroize::{Zeroize, Zeroizing};

pub const ENVELOPE_VERSION: u8 = 1;
pub const CHUNK_SIZE: usize = 1 << 20; // 1 MiB plaintext chunks
pub const MAX_ENVELOPE_BYTES: usize = MAX_BLOB_BYTES; // 64 MiB
pub const MAX_PLAINTEXT_BYTES: usize = MAX_ENVELOPE_BYTES - (64 << 10);

const MAGIC: &[u8; 4] = b"MDVS";
const TAG_LEN: usize = 16;
const WRAPPED_LEN: usize = 32 + TAG_LEN;
const SIGNATURE_LEN: usize = 64;

const DOMAIN_HEADER: &[u8] = b"markdev-sync/v1/envelope-header\0";
const DOMAIN_CONTEXT: &[u8] = b"markdev-sync/v1/context\0";
const DOMAIN_KEY_COMMIT: &[u8] = b"markdev-sync/v1/key-commit\0";
const DOMAIN_CHUNK: &[u8] = b"markdev-sync/v1/chunk\0";
const DOMAIN_WRAP: &[u8] = b"markdev-sync/v1/wrap\0";
const INFO_WRAP: &[u8] = b"markdev-sync/v1/key-wrap";

/// One paired device's signing (Ed25519) + key-agreement (X25519) identity.
pub struct DeviceKeyPair {
    signing: SigningKey,
    agreement_secret: Zeroizing<[u8; 32]>,
}

impl DeviceKeyPair {
    pub fn generate() -> Result<Self> {
        let mut signing_seed = Zeroizing::new([0u8; 32]);
        let mut agreement_seed = Zeroizing::new([0u8; 32]);
        getrandom::fill(&mut signing_seed[..]).map_err(|_| SyncError::RandomFailed)?;
        getrandom::fill(&mut agreement_seed[..]).map_err(|_| SyncError::RandomFailed)?;
        Ok(Self::from_seeds(&signing_seed, agreement_seed))
    }

    pub fn from_seeds(signing_seed: &[u8; 32], agreement_secret: Zeroizing<[u8; 32]>) -> Self {
        Self {
            signing: SigningKey::from_bytes(signing_seed),
            agreement_secret,
        }
    }

    pub fn signing_key(&self) -> &SigningKey {
        &self.signing
    }

    pub fn verifying_key(&self) -> VerifyingKey {
        self.signing.verifying_key()
    }

    pub fn agreement_public(&self) -> [u8; 32] {
        let mut secret = *self.agreement_secret;
        let pub_key = x25519(secret, X25519_BASEPOINT_BYTES);
        secret.zeroize();
        pub_key
    }

    /// Issues an identity-signed [`DeviceCertificate`] for this device.
    pub fn issue_certificate(
        &self,
        identity_signing_key: &SigningKey,
        device_id: impl Into<String>,
        issued_at: i64,
        expires_at: i64,
    ) -> Result<DeviceCertificate> {
        DeviceCertificate::issue(
            identity_signing_key,
            device_id,
            self.verifying_key().to_bytes(),
            self.agreement_public(),
            issued_at,
            expires_at,
        )
    }
}

impl fmt::Debug for DeviceKeyPair {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("DeviceKeyPair(..)")
    }
}

/// Snapshot metadata authenticated inside the encrypted envelope header.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EnvelopeMeta {
    pub lane: String,
    pub snapshot_id: String,
    pub parent_id: String,
}

/// Decrypted and verified vault envelope.
#[derive(Debug)]
pub struct OpenedEnvelope {
    pub sender_device_id: String,
    pub meta: EnvelopeMeta,
    pub payload: Zeroizing<Vec<u8>>,
}

struct KeyWrap {
    device_id: String,
    ephemeral_pub: [u8; 32],
    wrapped_key: [u8; WRAPPED_LEN],
}

struct Header {
    sender_device_id: String,
    meta: EnvelopeMeta,
    plaintext_len: u64,
    chunk_count: u32,
    key_commitment: [u8; 32],
    ciphertext_sha256: [u8; 32],
    wraps: Vec<KeyWrap>,
}

struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    fn remaining(&self) -> &'a [u8] {
        &self.buf[self.pos..]
    }

    fn take(&mut self, n: usize, what: &'static str) -> Result<&'a [u8]> {
        let end = self.pos.checked_add(n).ok_or(SyncError::Malformed(what))?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or(SyncError::Malformed(what))?;
        self.pos = end;
        Ok(slice)
    }

    fn u8(&mut self, what: &'static str) -> Result<u8> {
        Ok(self.take(1, what)?[0])
    }

    fn u32(&mut self, what: &'static str) -> Result<u32> {
        let b: [u8; 4] = self
            .take(4, what)?
            .try_into()
            .map_err(|_| SyncError::Malformed(what))?;
        Ok(u32::from_be_bytes(b))
    }

    fn u64(&mut self, what: &'static str) -> Result<u64> {
        let b: [u8; 8] = self
            .take(8, what)?
            .try_into()
            .map_err(|_| SyncError::Malformed(what))?;
        Ok(u64::from_be_bytes(b))
    }

    fn array<const N: usize>(&mut self, what: &'static str) -> Result<[u8; N]> {
        self.take(N, what)?
            .try_into()
            .map_err(|_| SyncError::Malformed(what))
    }

    fn text(&mut self, max_len: usize, what: &'static str) -> Result<&'a str> {
        let len = usize::from(self.u8(what)?);
        if len > max_len {
            return Err(SyncError::Malformed(what));
        }
        let raw = self.take(len, what)?;
        std::str::from_utf8(raw).map_err(|_| SyncError::Malformed(what))
    }
}

fn put_text(out: &mut Vec<u8>, s: &str) {
    out.push(u8::try_from(s.len()).unwrap_or(u8::MAX));
    out.extend_from_slice(s.as_bytes());
}

fn chunk_count_for(plaintext_len: usize) -> usize {
    plaintext_len.div_ceil(CHUNK_SIZE).max(1)
}

fn compute_key_commitment(content_key: &[u8; 32]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(DOMAIN_KEY_COMMIT);
    h.update(content_key);
    h.finalize().into()
}

fn constant_time_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff = 0u8;
    for i in 0..32 {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

fn diffie_hellman(secret: &[u8; 32], peer_public: &[u8; 32]) -> Result<Zeroizing<[u8; 32]>> {
    let mut local_secret = *secret;
    let shared = Zeroizing::new(x25519(local_secret, *peer_public));
    local_secret.zeroize();
    // Reject all-zero low-order X25519 points (RFC 7748 §6.1).
    if shared.iter().fold(0u8, |acc, &b| acc | b) == 0 {
        return Err(SyncError::DecryptFailed("low-order x25519 point"));
    }
    Ok(shared)
}

fn wrap_material(
    shared: &[u8; 32],
    ephemeral_pub: &[u8; 32],
    recipient_pub: &[u8; 32],
) -> Result<(Zeroizing<[u8; 32]>, [u8; 12])> {
    let mut salt = [0u8; 64];
    salt[..32].copy_from_slice(ephemeral_pub);
    salt[32..].copy_from_slice(recipient_pub);
    let hk = Hkdf::<Sha256>::new(Some(&salt), shared);
    let mut okm = Zeroizing::new([0u8; 44]);
    hk.expand(INFO_WRAP, &mut okm[..])
        .map_err(|_| SyncError::DecryptFailed("hkdf expand"))?;
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&okm[..32]);
    let mut nonce = [0u8; 12];
    nonce.copy_from_slice(&okm[32..]);
    Ok((key, nonce))
}

fn chunk_nonce(index: u64, is_last: bool) -> Nonce {
    let mut n = [0u8; 12];
    n[..8].copy_from_slice(&index.to_be_bytes());
    n[8] = u8::from(is_last);
    Nonce::from(n)
}

fn cipher_from_key(key: &Zeroizing<[u8; 32]>) -> ChaCha20Poly1305 {
    let mut raw = **key;
    let key_arr = Key::from(raw);
    raw.zeroize();
    ChaCha20Poly1305::new(&key_arr)
}

fn chunk_aad(context: &[u8; 32]) -> Vec<u8> {
    let mut aad = Vec::with_capacity(DOMAIN_CHUNK.len() + 32);
    aad.extend_from_slice(DOMAIN_CHUNK);
    aad.extend_from_slice(context);
    aad
}

fn wrap_aad(context: &[u8; 32], recipient_id: &str) -> Vec<u8> {
    let mut aad = Vec::with_capacity(DOMAIN_WRAP.len() + 33 + recipient_id.len());
    aad.extend_from_slice(DOMAIN_WRAP);
    aad.extend_from_slice(context);
    put_text(&mut aad, recipient_id);
    aad
}

fn header_signing_input(header_bytes: &[u8]) -> Vec<u8> {
    let mut msg = Vec::with_capacity(DOMAIN_HEADER.len() + header_bytes.len());
    msg.extend_from_slice(DOMAIN_HEADER);
    msg.extend_from_slice(header_bytes);
    msg
}

impl Header {
    fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(288 + self.wraps.len() * 144);
        out.extend_from_slice(MAGIC);
        out.push(ENVELOPE_VERSION);
        put_text(&mut out, &self.sender_device_id);
        put_text(&mut out, &self.meta.lane);
        put_text(&mut out, &self.meta.snapshot_id);
        put_text(&mut out, &self.meta.parent_id);
        out.extend_from_slice(&self.plaintext_len.to_be_bytes());
        out.extend_from_slice(&self.chunk_count.to_be_bytes());
        out.extend_from_slice(&self.key_commitment);
        out.extend_from_slice(&self.ciphertext_sha256);
        out.push(u8::try_from(self.wraps.len()).unwrap_or(u8::MAX));
        for w in &self.wraps {
            put_text(&mut out, &w.device_id);
            out.extend_from_slice(&w.ephemeral_pub);
            out.extend_from_slice(&w.wrapped_key);
        }
        out
    }

    fn parse(r: &mut Reader<'_>) -> Result<Self> {
        if &r.array::<4>("envelope magic")? != MAGIC {
            return Err(SyncError::Malformed("envelope magic"));
        }
        if r.u8("envelope version")? != ENVELOPE_VERSION {
            return Err(SyncError::Malformed("envelope version"));
        }
        let sender_device_id = r.text(64, "sender_device_id")?.to_string();
        check_id(&sender_device_id, "sender_device_id")
            .map_err(|_| SyncError::Malformed("sender_device_id"))?;
        let lane = r.text(64, "lane")?.to_string();
        check_lane(&lane).map_err(|_| SyncError::Malformed("lane"))?;
        let snapshot_id = r.text(64, "snapshot_id")?.to_string();
        check_id(&snapshot_id, "snapshot_id").map_err(|_| SyncError::Malformed("snapshot_id"))?;
        let parent_id = r.text(64, "parent_id")?.to_string();
        if !parent_id.is_empty() {
            check_id(&parent_id, "parent_id").map_err(|_| SyncError::Malformed("parent_id"))?;
        }
        let plaintext_len = r.u64("plaintext_len")?;
        if plaintext_len > MAX_PLAINTEXT_BYTES as u64 {
            return Err(SyncError::SizeCapExceeded {
                limit: MAX_PLAINTEXT_BYTES,
                actual: usize::try_from(plaintext_len).unwrap_or(usize::MAX),
            });
        }
        let chunk_count = r.u32("chunk_count")?;
        if usize::try_from(chunk_count) != Ok(chunk_count_for(plaintext_len as usize)) {
            return Err(SyncError::Malformed("chunk_count"));
        }
        let key_commitment = r.array("key_commitment")?;
        let ciphertext_sha256 = r.array("ciphertext_sha256")?;
        let recipient_count = usize::from(r.u8("recipient_count")?);
        if recipient_count == 0 || recipient_count > MAX_RECIPIENTS {
            return Err(SyncError::Malformed("recipient_count"));
        }
        let mut wraps = Vec::with_capacity(recipient_count);
        for _ in 0..recipient_count {
            let device_id = r.text(64, "recipient_device_id")?.to_string();
            check_id(&device_id, "recipient_device_id")
                .map_err(|_| SyncError::Malformed("recipient_device_id"))?;
            if wraps.iter().any(|w: &KeyWrap| w.device_id == device_id) {
                return Err(SyncError::Malformed("duplicate recipient"));
            }
            wraps.push(KeyWrap {
                device_id,
                ephemeral_pub: r.array("ephemeral_pub")?,
                wrapped_key: r.array("wrapped_key")?,
            });
        }
        Ok(Self {
            sender_device_id,
            meta: EnvelopeMeta {
                lane,
                snapshot_id,
                parent_id,
            },
            plaintext_len,
            chunk_count,
            key_commitment,
            ciphertext_sha256,
            wraps,
        })
    }

    fn context_hash(&self) -> [u8; 32] {
        let mut h = Sha256::new();
        h.update(DOMAIN_CONTEXT);
        h.update([ENVELOPE_VERSION]);
        for text in [
            &self.sender_device_id,
            &self.meta.lane,
            &self.meta.snapshot_id,
            &self.meta.parent_id,
        ] {
            h.update([u8::try_from(text.len()).unwrap_or(u8::MAX)]);
            h.update(text.as_bytes());
        }
        h.update(self.plaintext_len.to_be_bytes());
        h.update(self.chunk_count.to_be_bytes());
        h.update(self.key_commitment);
        h.finalize().into()
    }
}

/// Encrypts and authenticates `payload` into a sealed E2EE vault blob capped at
/// [`MAX_ENVELOPE_BYTES`] (64 MiB).
///
/// Every recipient [`DeviceCertificate`] is strictly verified against
/// `identity_verifying_key`, `now_unix_secs`, and `revoked_device_ids` BEFORE
/// any content key is wrapped, preventing a malicious relay from injecting
/// rogue X25519 recipient keys.
#[allow(clippy::too_many_arguments)]
pub fn seal_envelope(
    sender_device_id: &str,
    sender: &DeviceKeyPair,
    meta: &EnvelopeMeta,
    recipients: &[DeviceCertificate],
    identity_verifying_key: &VerifyingKey,
    now_unix_secs: i64,
    revoked_device_ids: &[String],
    payload: &[u8],
) -> Result<Vec<u8>> {
    check_id(sender_device_id, "sender_device_id")?;
    check_lane(&meta.lane)?;
    check_id(&meta.snapshot_id, "snapshot_id")?;
    if !meta.parent_id.is_empty() {
        check_id(&meta.parent_id, "parent_id")?;
    }
    if recipients.is_empty() || recipients.len() > MAX_RECIPIENTS {
        return Err(SyncError::InvalidInput("recipients"));
    }
    if payload.len() > MAX_PLAINTEXT_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_PLAINTEXT_BYTES,
            actual: payload.len(),
        });
    }
    for (i, cert) in recipients.iter().enumerate() {
        cert.verify(identity_verifying_key, now_unix_secs, revoked_device_ids)?;
        if recipients[..i]
            .iter()
            .any(|r| r.device_id == cert.device_id)
        {
            return Err(SyncError::InvalidInput("duplicate recipient"));
        }
    }

    let mut content_key = Zeroizing::new([0u8; 32]);
    getrandom::fill(&mut content_key[..]).map_err(|_| SyncError::RandomFailed)?;
    let key_commitment = compute_key_commitment(&content_key);

    let chunk_count = chunk_count_for(payload.len());
    let mut header = Header {
        sender_device_id: sender_device_id.to_string(),
        meta: meta.clone(),
        plaintext_len: payload.len() as u64,
        chunk_count: u32::try_from(chunk_count).map_err(|_| SyncError::SizeCapExceeded {
            limit: MAX_PLAINTEXT_BYTES,
            actual: payload.len(),
        })?,
        key_commitment,
        ciphertext_sha256: [0u8; 32],
        wraps: Vec::with_capacity(recipients.len()),
    };
    let context = header.context_hash();

    let cipher = cipher_from_key(&content_key);
    let aad = chunk_aad(&context);

    let mut ciphertext = Vec::with_capacity(payload.len() + chunk_count * TAG_LEN);
    for idx in 0..chunk_count {
        let start = idx * CHUNK_SIZE;
        let end = (start + CHUNK_SIZE).min(payload.len());
        let mut buf = Zeroizing::new(Vec::with_capacity(end - start + TAG_LEN));
        buf.extend_from_slice(&payload[start..end]);
        cipher
            .encrypt_in_place(
                &chunk_nonce(idx as u64, idx + 1 == chunk_count),
                &aad,
                &mut *buf,
            )
            .map_err(|_| SyncError::DecryptFailed("chunk encryption"))?;
        ciphertext.extend_from_slice(&buf);
    }
    header.ciphertext_sha256 = Sha256::digest(&ciphertext).into();

    for cert in recipients {
        let mut eph_secret = Zeroizing::new([0u8; 32]);
        getrandom::fill(&mut eph_secret[..]).map_err(|_| SyncError::RandomFailed)?;
        let mut eph_copy = *eph_secret;
        let eph_pub = x25519(eph_copy, X25519_BASEPOINT_BYTES);
        eph_copy.zeroize();
        let shared = diffie_hellman(&eph_secret, &cert.x25519_public)?;
        let (wrap_key, wrap_nonce) = wrap_material(&shared, &eph_pub, &cert.x25519_public)?;
        let mut buf = Zeroizing::new(Vec::with_capacity(WRAPPED_LEN));
        buf.extend_from_slice(&content_key[..]);
        cipher_from_key(&wrap_key)
            .encrypt_in_place(
                &Nonce::from(wrap_nonce),
                &wrap_aad(&context, &cert.device_id),
                &mut *buf,
            )
            .map_err(|_| SyncError::DecryptFailed("key wrap"))?;
        let mut wrapped_key = [0u8; WRAPPED_LEN];
        wrapped_key.copy_from_slice(&buf);
        header.wraps.push(KeyWrap {
            device_id: cert.device_id.clone(),
            ephemeral_pub: eph_pub,
            wrapped_key,
        });
    }

    let header_bytes = header.encode();
    let sig = sender
        .signing_key()
        .sign(&header_signing_input(&header_bytes));
    let total_len = header_bytes.len() + SIGNATURE_LEN + ciphertext.len();
    if total_len > MAX_ENVELOPE_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_ENVELOPE_BYTES,
            actual: total_len,
        });
    }

    let mut out = Vec::with_capacity(total_len);
    out.extend_from_slice(&header_bytes);
    out.extend_from_slice(&sig.to_bytes());
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

/// Verifies:
/// 1. 64 MiB cap & header structure
/// 2. Expected lane match
/// 3. Sender's [`DeviceCertificate`] looked up by `header.sender_device_id` and
///    strictly verified against `identity_verifying_key`, `now_unix_secs`, and
///    `revoked_device_ids`
/// 4. Strict Ed25519 header signature (`verify_strict`) under that certified sender key
/// 5. Ciphertext length & SHA-256 hash
/// 6. X25519+HKDF+AEAD key unwrap AND key-commitment verification (`H(commit||key)`)
/// 7. Chunk-by-chunk AEAD authentication
///
/// Fails closed on any mismatch, wrong key, revoked cert, or tampered byte.
#[allow(clippy::too_many_arguments)]
pub fn open_envelope(
    sealed: &[u8],
    expected_lane: &str,
    identity_verifying_key: &VerifyingKey,
    certified_devices: &BTreeMap<String, DeviceCertificate>,
    now_unix_secs: i64,
    revoked_device_ids: &[String],
    recipient_device_id: &str,
    recipient_keys: &DeviceKeyPair,
) -> Result<OpenedEnvelope> {
    if sealed.len() > MAX_ENVELOPE_BYTES {
        return Err(SyncError::SizeCapExceeded {
            limit: MAX_ENVELOPE_BYTES,
            actual: sealed.len(),
        });
    }
    let mut reader = Reader::new(sealed);
    let header = Header::parse(&mut reader)?;
    let header_end = reader.pos;
    let header_bytes = &sealed[..header_end];

    if header.meta.lane != expected_lane {
        return Err(SyncError::Malformed("lane mismatch"));
    }

    let sender_cert = certified_devices
        .get(&header.sender_device_id)
        .ok_or(SyncError::CertificateInvalid("unknown sender device"))?;
    if sender_cert.device_id != header.sender_device_id {
        return Err(SyncError::CertificateInvalid(
            "sender certificate device_id mismatch",
        ));
    }
    let sender_vk =
        sender_cert.verify(identity_verifying_key, now_unix_secs, revoked_device_ids)?;

    let sig_bytes: [u8; SIGNATURE_LEN] = reader.array("header_signature")?;
    let sig = Signature::from_bytes(&sig_bytes);
    sender_vk
        .verify_strict(&header_signing_input(header_bytes), &sig)
        .map_err(|_| SyncError::SignatureInvalid("envelope header signature"))?;

    let ciphertext = reader.remaining();
    let expected_ct_len = header
        .plaintext_len
        .checked_add(u64::from(header.chunk_count) * TAG_LEN as u64)
        .ok_or(SyncError::Malformed("ciphertext length overflow"))?;
    if ciphertext.len() as u64 != expected_ct_len {
        return Err(SyncError::Malformed("ciphertext length mismatch"));
    }

    let actual_ct_hash: [u8; 32] = Sha256::digest(ciphertext).into();
    if !constant_time_eq_32(&actual_ct_hash, &header.ciphertext_sha256) {
        return Err(SyncError::DecryptFailed("ciphertext hash mismatch"));
    }

    let wrap = header
        .wraps
        .iter()
        .find(|w| w.device_id == recipient_device_id)
        .ok_or(SyncError::NotARecipient)?;

    let context = header.context_hash();
    let shared = diffie_hellman(&recipient_keys.agreement_secret, &wrap.ephemeral_pub)?;
    let (wrap_key, wrap_nonce) = wrap_material(
        &shared,
        &wrap.ephemeral_pub,
        &recipient_keys.agreement_public(),
    )?;
    let mut key_buf = Zeroizing::new(wrap.wrapped_key.to_vec());
    cipher_from_key(&wrap_key)
        .decrypt_in_place(
            &Nonce::from(wrap_nonce),
            &wrap_aad(&context, recipient_device_id),
            &mut *key_buf,
        )
        .map_err(|_| SyncError::DecryptFailed("key unwrap"))?;
    if key_buf.len() != 32 {
        return Err(SyncError::DecryptFailed("unwrapped key length"));
    }
    let mut content_key = Zeroizing::new([0u8; 32]);
    content_key.copy_from_slice(&key_buf);

    // Key-committing check before decrypting any chunk.
    let actual_commit = compute_key_commitment(&content_key);
    if !constant_time_eq_32(&actual_commit, &header.key_commitment) {
        return Err(SyncError::DecryptFailed("key commitment mismatch"));
    }

    let cipher = cipher_from_key(&content_key);
    let aad = chunk_aad(&context);
    let chunk_count = header.chunk_count as usize;
    let mut payload = Zeroizing::new(Vec::with_capacity(header.plaintext_len as usize));
    let mut offset = 0usize;
    for idx in 0..chunk_count {
        let is_last = idx + 1 == chunk_count;
        let len = if is_last {
            ciphertext.len() - offset
        } else {
            CHUNK_SIZE + TAG_LEN
        };
        let chunk = ciphertext
            .get(offset..offset + len)
            .ok_or(SyncError::Malformed("chunk bounds"))?;
        offset += len;
        let mut buf = Zeroizing::new(chunk.to_vec());
        cipher
            .decrypt_in_place(&chunk_nonce(idx as u64, is_last), &aad, &mut *buf)
            .map_err(|_| SyncError::DecryptFailed("chunk authentication"))?;
        payload.extend_from_slice(&buf);
    }

    if payload.len() as u64 != header.plaintext_len {
        return Err(SyncError::Malformed("decrypted plaintext length"));
    }

    Ok(OpenedEnvelope {
        sender_device_id: header.sender_device_id,
        meta: header.meta,
        payload,
    })
}
