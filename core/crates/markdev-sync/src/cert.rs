//! Identity-signed device certificates binding `(device_id, ed25519_public, x25519_public)`
//! to the account's pinned Ed25519 identity key.
//!
//! Prevents an untrusted relay from injecting rogue X25519 recipient keys or
//! spoofing sender device identities.

use crate::auth::check_id;
use crate::error::{Result, SyncError};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};

const CERT_VERSION: u8 = 1;
const DOMAIN_CERT: &[u8] = b"markdev-sync/v1/device-cert\0";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceCertificate {
    pub device_id: String,
    pub ed25519_public: [u8; 32],
    pub x25519_public: [u8; 32],
    pub issued_at: i64,
    pub expires_at: i64,
    pub identity_signature: [u8; 64],
}

impl DeviceCertificate {
    fn signing_input(
        device_id: &str,
        ed25519_public: &[u8; 32],
        x25519_public: &[u8; 32],
        issued_at: i64,
        expires_at: i64,
    ) -> Vec<u8> {
        let mut msg =
            Vec::with_capacity(DOMAIN_CERT.len() + 1 + 1 + device_id.len() + 32 + 32 + 16);
        msg.extend_from_slice(DOMAIN_CERT);
        msg.push(CERT_VERSION);
        msg.push(u8::try_from(device_id.len()).unwrap_or(u8::MAX));
        msg.extend_from_slice(device_id.as_bytes());
        msg.extend_from_slice(ed25519_public);
        msg.extend_from_slice(x25519_public);
        msg.extend_from_slice(&issued_at.to_be_bytes());
        msg.extend_from_slice(&expires_at.to_be_bytes());
        msg
    }

    /// Issues an identity-signed certificate for a paired device.
    pub fn issue(
        identity_signing_key: &SigningKey,
        device_id: impl Into<String>,
        ed25519_public: [u8; 32],
        x25519_public: [u8; 32],
        issued_at: i64,
        expires_at: i64,
    ) -> Result<Self> {
        let device_id = device_id.into();
        check_id(&device_id, "device_id")?;
        if expires_at <= issued_at {
            return Err(SyncError::InvalidInput("certificate expiry"));
        }
        // Reject all-zero low-order X25519 public keys.
        if x25519_public.iter().fold(0u8, |acc, &b| acc | b) == 0 {
            return Err(SyncError::InvalidInput("x25519_public"));
        }
        // Ensure ed25519_public is a valid curve point.
        let _ = VerifyingKey::from_bytes(&ed25519_public)
            .map_err(|_| SyncError::InvalidInput("ed25519_public"))?;

        let msg = Self::signing_input(
            &device_id,
            &ed25519_public,
            &x25519_public,
            issued_at,
            expires_at,
        );
        let sig = identity_signing_key.sign(&msg);
        Ok(Self {
            device_id,
            ed25519_public,
            x25519_public,
            issued_at,
            expires_at,
            identity_signature: sig.to_bytes(),
        })
    }

    /// Strictly verifies this certificate against the account's pinned identity
    /// verifying key, current Unix seconds, and revoked device list.
    pub fn verify(
        &self,
        identity_verifying_key: &VerifyingKey,
        now_unix_secs: i64,
        revoked_device_ids: &[String],
    ) -> Result<VerifyingKey> {
        check_id(&self.device_id, "device_id")
            .map_err(|_| SyncError::CertificateInvalid("device_id"))?;
        if revoked_device_ids.iter().any(|r| r == &self.device_id) {
            return Err(SyncError::CertificateInvalid("device revoked"));
        }
        if self.expires_at <= self.issued_at {
            return Err(SyncError::CertificateInvalid("invalid validity window"));
        }
        if now_unix_secs < self.issued_at || now_unix_secs >= self.expires_at {
            return Err(SyncError::CertificateInvalid("expired or not yet valid"));
        }
        if self.x25519_public.iter().fold(0u8, |acc, &b| acc | b) == 0 {
            return Err(SyncError::CertificateInvalid("low-order x25519 key"));
        }
        let device_vk = VerifyingKey::from_bytes(&self.ed25519_public)
            .map_err(|_| SyncError::CertificateInvalid("invalid ed25519 key"))?;
        let msg = Self::signing_input(
            &self.device_id,
            &self.ed25519_public,
            &self.x25519_public,
            self.issued_at,
            self.expires_at,
        );
        let sig = Signature::from_bytes(&self.identity_signature);
        identity_verifying_key
            .verify_strict(&msg, &sig)
            .map_err(|_| SyncError::CertificateInvalid("identity signature invalid"))?;
        Ok(device_vk)
    }
}
