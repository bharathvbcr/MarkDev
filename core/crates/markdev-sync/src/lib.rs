//! Optional End-to-End Encrypted (E2EE) Vault Sync Adapter for MarkDev.
//!
//! MarkDev remains 100% free and offline-first for local vaults. This crate is
//! strictly opt-in behind a paired Labs Geek `device_sync` session over
//! `gitpulse-relay` (`/v1/sync/markdev-<vault_id>/snapshots`).

pub mod auth;
pub mod cert;
pub mod envelope;
pub mod error;
pub mod fs_safe;
pub mod session;
pub mod snapshot;

pub use auth::{
    frame_put_snapshot_body, parse_put_snapshot_body, sign_request, signing_message,
    snapshot_get_uri, snapshots_list_uri, snapshots_put_uri, vault_lane_name, verify_request,
    RelaySnapshotMeta, RequestHeaders, RequestTimestampClock, DEVICE_HEADER, MAX_BLOB_BYTES,
    SIGNATURE_HEADER, TIMESTAMP_HEADER,
};
pub use cert::DeviceCertificate;
pub use envelope::{
    open_envelope, seal_envelope, DeviceKeyPair, EnvelopeMeta, OpenedEnvelope, MAX_ENVELOPE_BYTES,
    MAX_PLAINTEXT_BYTES,
};
pub use error::{Result, SyncError};
pub use session::{
    validate_relay_url, LaneWatermark, SignedRelayRequest, SyncSessionConfig, VaultSyncAdapter,
    DEVICE_SYNC_FEATURE,
};
pub use snapshot::{
    apply_snapshot_to_vault, conflict_copy_path, conflict_copy_path_with_suffix, decode_snapshot,
    encode_snapshot, pack_vault_incremental, scan_vault, scan_vault_detailed, try_three_way_merge,
    validate_vault_rel_path, ApplyReport, ConflictRecord, ManifestEntry, ScanResult,
    SnapshotFileDelta, UnsyncableEntry, VaultManifest, VaultSnapshot, MAX_SNAPSHOT_PAYLOAD_BYTES,
    MAX_SNAPSHOT_RAW_BYTES,
};

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::SigningKey;
    use sha2::Digest;
    use std::collections::BTreeMap;
    use std::fs;
    use tempfile::TempDir;

    const NOW_MS: i64 = 1_700_000_001_000;
    const NOW_SECS: i64 = NOW_MS / 1000;
    const CERT_ISSUED: i64 = NOW_SECS - 60;
    const CERT_EXPIRES: i64 = NOW_SECS + 86_400;

    fn identity_key() -> SigningKey {
        SigningKey::from_bytes(&[0x42u8; 32])
    }

    fn paired_config(device_id: &str) -> SyncSessionConfig {
        SyncSessionConfig {
            enabled: true,
            relay_url: "https://relay.gitpulse.dev".to_string(),
            device_id: device_id.to_string(),
            paired: true,
            entitled_features: vec![DEVICE_SYNC_FEATURE.to_string()],
        }
    }

    fn cert_map(certs: &[DeviceCertificate]) -> BTreeMap<String, DeviceCertificate> {
        certs
            .iter()
            .map(|c| (c.device_id.clone(), c.clone()))
            .collect()
    }

    #[test]
    fn canonical_signature_matches_gitpulse_relay_contract_and_rejects_tampering() {
        let keys = DeviceKeyPair::generate().unwrap();
        let body = br#"{"hello":"world"}"#;
        let uri = snapshots_put_uri("personal").unwrap();
        assert_eq!(uri, "/v1/sync/markdev-personal/snapshots");

        let canonical = signing_message("PUT", &uri, 1_700_000_000_123, body).unwrap();
        let canonical_str = String::from_utf8(canonical).unwrap();
        let expected_hash = "93a23971a914e5eacbf0a8d25154cda309c3c1c72fbb9914d47c60f3cb681588";
        assert_eq!(
            canonical_str,
            format!("PUT\n/v1/sync/markdev-personal/snapshots\n1700000000123\n{expected_hash}")
        );

        let headers = sign_request(
            keys.signing_key(),
            "dev_mac_01",
            "PUT",
            &uri,
            1_700_000_000_123,
            body,
        )
        .unwrap();
        let pairs = headers.pairs();
        assert_eq!(pairs[0], (DEVICE_HEADER, "dev_mac_01".to_string()));
        assert_eq!(pairs[1], (TIMESTAMP_HEADER, "1700000000123".to_string()));
        assert_eq!(pairs[2].0, SIGNATURE_HEADER);

        verify_request(
            &keys.verifying_key(),
            "PUT",
            &uri,
            1_700_000_000_123,
            body,
            &headers.signature_b64,
        )
        .unwrap();

        assert!(verify_request(
            &keys.verifying_key(),
            "POST",
            &uri,
            1_700_000_000_123,
            body,
            &headers.signature_b64,
        )
        .is_err());
        assert!(verify_request(
            &keys.verifying_key(),
            "PUT",
            "/v1/sync/markdev-other/snapshots",
            1_700_000_000_123,
            body,
            &headers.signature_b64,
        )
        .is_err());
        assert!(verify_request(
            &keys.verifying_key(),
            "PUT",
            &uri,
            1_700_000_000_124,
            body,
            &headers.signature_b64,
        )
        .is_err());
        assert!(verify_request(
            &keys.verifying_key(),
            "PUT",
            &uri,
            1_700_000_000_123,
            b"{}",
            &headers.signature_b64,
        )
        .is_err());
    }

    #[test]
    fn offline_first_entitlement_and_https_url_gates_refuse_unsafe_configs() {
        let keys = DeviceKeyPair::generate().unwrap();
        let err = VaultSyncAdapter::new(SyncSessionConfig::offline_default(), keys)
            .err()
            .unwrap();
        assert!(matches!(err, SyncError::SyncNotEnabled(_)));

        let keys2 = DeviceKeyPair::generate().unwrap();
        let unpaid = SyncSessionConfig {
            enabled: true,
            relay_url: "https://relay.gitpulse.dev".to_string(),
            device_id: "dev_free".to_string(),
            paired: true,
            entitled_features: vec!["primary_local".to_string()],
        };
        let err2 = VaultSyncAdapter::new(unpaid, keys2).err().unwrap();
        assert!(matches!(err2, SyncError::FeatureRequired("device_sync")));

        // NIT: Plaintext http:// is rejected outside loopback, allowed on loopback.
        assert!(validate_relay_url("https://relay.gitpulse.dev").is_ok());
        assert!(validate_relay_url("http://127.0.0.1:8080").is_ok());
        assert!(validate_relay_url("http://localhost:8080").is_ok());
        assert!(validate_relay_url("http://[::1]:8080").is_ok());
        assert!(validate_relay_url("http://relay.gitpulse.dev").is_err());
        assert!(validate_relay_url("http://127.0.0.1.evil.com").is_err());
    }

    #[test]
    fn round_trip_encrypt_decrypt_certified_and_incremental_push_pull_with_watermark() {
        let src_dir = TempDir::new().unwrap();
        let dst_dir = TempDir::new().unwrap();

        fs::create_dir_all(src_dir.path().join("Projects")).unwrap();
        fs::create_dir_all(src_dir.path().join(".git")).unwrap();
        fs::write(src_dir.path().join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
        fs::write(src_dir.path().join("Inbox.md"), "# Inbox\n- Item 1\n").unwrap();
        fs::write(
            src_dir.path().join("Projects/Spec.md"),
            "# Spec\nDeterministic vault sync.\n",
        )
        .unwrap();

        let id_sk = identity_key();
        let id_vk = id_sk.verifying_key();
        let dev_a_keys = DeviceKeyPair::generate().unwrap();
        let dev_b_keys = DeviceKeyPair::generate().unwrap();
        let cert_a = dev_a_keys
            .issue_certificate(&id_sk, "dev_a", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let cert_b = dev_b_keys
            .issue_certificate(&id_sk, "dev_b", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let recipients = vec![cert_a.clone(), cert_b.clone()];
        let certs = cert_map(&recipients);

        let dev_a = VaultSyncAdapter::new(paired_config("dev_a"), dev_a_keys).unwrap();
        let dev_b = VaultSyncAdapter::new(paired_config("dev_b"), dev_b_keys).unwrap();

        let (snap1, req1) = dev_a
            .prepare_push(
                src_dir.path(),
                "my-notes",
                "snap_001",
                "",
                "2026-11-24T00:00:00Z",
                None,
                &recipients,
                &id_vk,
                &[],
                NOW_MS,
            )
            .unwrap();

        assert_eq!(snap1.manifest.entries.len(), 2);
        assert!(snap1
            .manifest
            .entries
            .iter()
            .all(|e| !e.path.to_ascii_lowercase().contains(".git")));

        verify_request(
            &dev_a.keys().verifying_key(),
            req1.method,
            &req1.request_uri,
            req1.headers.timestamp_ms,
            &req1.body,
            &req1.headers.signature_b64,
        )
        .unwrap();
        let (meta, sealed_blob) = parse_put_snapshot_body(&req1.body).unwrap();
        assert_eq!(meta.snapshot_id, "snap_001");
        assert_eq!(meta.size, sealed_blob.len());

        let mut watermark = LaneWatermark::new();
        let received1 = dev_b
            .open_fetched_snapshot(
                "my-notes",
                "snap_001",
                Some(""),
                sealed_blob,
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                Some((&mut watermark, 1)),
            )
            .unwrap();
        assert_eq!(received1.manifest, snap1.manifest);

        // S2: Replaying same or older seq fails closed.
        assert!(matches!(
            watermark.advance(1, &received1),
            Err(SyncError::RollbackDetected(_))
        ));

        // S2: Relay substituting snap_001 when client asked for snap_009 fails closed.
        assert!(matches!(
            dev_b.open_fetched_snapshot(
                "my-notes",
                "snap_009",
                None,
                sealed_blob,
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                None,
            ),
            Err(SyncError::RollbackDetected(_))
        ));

        let report1 = apply_snapshot_to_vault(dst_dir.path(), &received1, None, None).unwrap();
        assert_eq!(report1.written.len(), 2);
        assert!(report1.conflicts.is_empty());

        // Incremental snapshot: modify only Inbox.md -> only 1 upserted file travels.
        fs::write(
            src_dir.path().join("Inbox.md"),
            "# Inbox\n- Item 1\n- Item 2\n",
        )
        .unwrap();
        let (snap2, req2) = dev_a
            .prepare_push(
                src_dir.path(),
                "my-notes",
                "snap_002",
                "snap_001",
                "2026-11-24T00:05:00Z",
                Some(&snap1.manifest),
                &recipients,
                &id_vk,
                &[],
                NOW_MS + 1000,
            )
            .unwrap();
        assert_eq!(snap2.upserted.len(), 1);
        assert_eq!(snap2.upserted[0].path, "Inbox.md");

        let (_, sealed2) = parse_put_snapshot_body(&req2.body).unwrap();
        let received2 = dev_b
            .open_fetched_snapshot(
                "my-notes",
                "snap_002",
                Some("snap_001"),
                sealed2,
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                Some((&mut watermark, 2)),
            )
            .unwrap();
        let report2 =
            apply_snapshot_to_vault(dst_dir.path(), &received2, Some(&snap1.manifest), None)
                .unwrap();
        assert_eq!(report2.written, vec!["Inbox.md".to_string()]);
        assert_eq!(
            fs::read_to_string(dst_dir.path().join("Inbox.md")).unwrap(),
            "# Inbox\n- Item 1\n- Item 2\n"
        );
    }

    #[test]
    fn wrong_key_revoked_cert_and_tampered_ciphertext_fail_closed() {
        let id_sk = identity_key();
        let id_vk = id_sk.verifying_key();
        let rogue_id_sk = SigningKey::from_bytes(&[0x99u8; 32]);

        let sender = DeviceKeyPair::generate().unwrap();
        let recipient = DeviceKeyPair::generate().unwrap();
        let attacker = DeviceKeyPair::generate().unwrap();

        let sender_cert = sender
            .issue_certificate(&id_sk, "dev_sender", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let rec_cert = recipient
            .issue_certificate(&id_sk, "dev_rec", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let rogue_cert = attacker
            .issue_certificate(&rogue_id_sk, "dev_rogue", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();

        let meta = EnvelopeMeta {
            lane: "markdev-vault1".to_string(),
            snapshot_id: "snap_sec".to_string(),
            parent_id: String::new(),
        };

        // S7: Sealing to an uncertified/rogue-identity recipient is rejected before encryption.
        assert!(matches!(
            seal_envelope(
                "dev_sender",
                &sender,
                &meta,
                &[rogue_cert],
                &id_vk,
                NOW_SECS,
                &[],
                b"secret",
            ),
            Err(SyncError::CertificateInvalid(_))
        ));

        // S7: Sealing to a revoked recipient is rejected.
        assert!(matches!(
            seal_envelope(
                "dev_sender",
                &sender,
                &meta,
                std::slice::from_ref(&rec_cert),
                &id_vk,
                NOW_SECS,
                &["dev_rec".to_string()],
                b"secret",
            ),
            Err(SyncError::CertificateInvalid(_))
        ));

        let sealed = seal_envelope(
            "dev_sender",
            &sender,
            &meta,
            std::slice::from_ref(&rec_cert),
            &id_vk,
            NOW_SECS,
            &[],
            b"top secret note contents",
        )
        .unwrap();
        let certs = cert_map(&[sender_cert, rec_cert]);

        // 1. Wrong identity verifying key fails certificate verification.
        assert!(matches!(
            open_envelope(
                &sealed,
                "markdev-vault1",
                &rogue_id_sk.verifying_key(),
                &certs,
                NOW_SECS,
                &[],
                "dev_rec",
                &recipient,
            ),
            Err(SyncError::CertificateInvalid(_))
        ));

        // 2. Wrong recipient private key fails key unwrap.
        assert!(matches!(
            open_envelope(
                &sealed,
                "markdev-vault1",
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                "dev_rec",
                &attacker,
            ),
            Err(SyncError::DecryptFailed(_))
        ));

        // 3. Unlisted recipient fails with NotARecipient.
        assert!(matches!(
            open_envelope(
                &sealed,
                "markdev-vault1",
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                "dev_stranger",
                &attacker,
            ),
            Err(SyncError::NotARecipient)
        ));

        // 4. Tampering one ciphertext byte fails closed.
        let mut tampered = sealed.clone();
        let last = tampered.len() - 1;
        tampered[last] ^= 0x01;
        assert!(matches!(
            open_envelope(
                &tampered,
                "markdev-vault1",
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                "dev_rec",
                &recipient,
            ),
            Err(SyncError::DecryptFailed(_))
        ));

        // 5. Wrong expected lane fails closed.
        assert!(matches!(
            open_envelope(
                &sealed,
                "markdev-other",
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                "dev_rec",
                &recipient,
            ),
            Err(SyncError::Malformed("lane mismatch"))
        ));
    }

    #[test]
    fn s1_and_s5_reject_git_aliases_windows_reserved_symlinks_and_casefold_nfc_collisions() {
        // S1: Case-insensitive .git aliases, Windows 8.3, ADS, trailing dots/spaces, reserved names
        for bad in [
            "../escape.md",
            "Notes/../../etc/passwd",
            "/etc/passwd",
            "C:\\Windows\\win.ini",
            "Notes\\sub.md",
            ".git/config",
            ".GIT/config",
            ".Git/x",
            ".git./x",
            ".git /x",
            "sub/.GIT/HEAD",
            "GIT~1/config",
            "git~2/HEAD",
            ".git::$INDEX_ALLOCATION/x",
            "Notes/file:stream.md",
            "Notes/trailing.",
            "Notes/trailing ",
            "CON.md",
            "Notes/nul",
            "AUX.txt",
            "com1.md",
            "./Note.md",
            "Note\0.md",
            "",
        ] {
            assert!(
                matches!(
                    validate_vault_rel_path(bad),
                    Err(SyncError::PathTraversal(_))
                ),
                "expected PathTraversal for {bad:?}"
            );
        }

        // S5: Casefold collision (`Note.md` vs `note.md`) is rejected by manifest verification.
        let b3 = blake3::hash(b"a").to_hex().to_string();
        let s2 = crate::auth::hex_encode(&sha2::Sha256::digest(b"a"));
        let colliding = VaultManifest::from_entries(vec![
            ManifestEntry {
                path: "Note.md".to_string(),
                size: 1,
                blake3_hex: b3.clone(),
                sha256_hex: s2.clone(),
            },
            ManifestEntry {
                path: "note.md".to_string(),
                size: 1,
                blake3_hex: b3.clone(),
                sha256_hex: s2.clone(),
            },
        ]);
        assert!(matches!(
            colliding.verify_digests(),
            Err(SyncError::PathCollision(_))
        ));

        // S5: NFC vs NFD Unicode collision (`Cafe\u{0301}.md` vs `Caf\u{00e9}.md`) is rejected.
        let nfc_collide = VaultManifest::from_entries(vec![
            ManifestEntry {
                path: "Caf\u{00e9}.md".to_string(),
                size: 1,
                blake3_hex: b3.clone(),
                sha256_hex: s2.clone(),
            },
            ManifestEntry {
                path: "Cafe\u{0301}.md".to_string(),
                size: 1,
                blake3_hex: b3.clone(),
                sha256_hex: s2.clone(),
            },
        ]);
        assert!(matches!(
            nfc_collide.verify_digests(),
            Err(SyncError::PathCollision(_))
        ));

        // Symlink inside vault directory is rejected during scan_vault.
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let vault = TempDir::new().unwrap();
            let outside = TempDir::new().unwrap();
            let secret = outside.path().join("secret.md");
            fs::write(&secret, "do not exfiltrate").unwrap();
            symlink(&secret, vault.path().join("link.md")).unwrap();

            let err = scan_vault(vault.path()).unwrap_err();
            assert!(matches!(err, SyncError::SymlinkRejected(_)));
        }
    }

    #[test]
    fn sixty_four_mib_cap_is_enforced_on_seal_frame_and_decode() {
        let id_sk = identity_key();
        let id_vk = id_sk.verifying_key();
        let sender = DeviceKeyPair::generate().unwrap();
        let recipient = DeviceKeyPair::generate().unwrap();
        let sender_cert = sender
            .issue_certificate(&id_sk, "dev_sender", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let rec_cert = recipient
            .issue_certificate(&id_sk, "dev_rec", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let certs = cert_map(&[sender_cert, rec_cert.clone()]);
        let meta = EnvelopeMeta {
            lane: "markdev-big".to_string(),
            snapshot_id: "snap_big".to_string(),
            parent_id: String::new(),
        };

        let oversized = vec![0u8; MAX_PLAINTEXT_BYTES + 1];
        assert!(matches!(
            seal_envelope(
                "dev_sender",
                &sender,
                &meta,
                &[rec_cert],
                &id_vk,
                NOW_SECS,
                &[],
                &oversized,
            ),
            Err(SyncError::SizeCapExceeded { .. })
        ));

        let over_blob = vec![0xAAu8; MAX_BLOB_BYTES + 1];
        let relay_meta = RelaySnapshotMeta {
            snapshot_id: "snap_big".to_string(),
            parent_id: String::new(),
            created_at: "2026-11-24T00:00:00Z".to_string(),
            size: over_blob.len(),
            recipients: vec!["dev_rec".to_string()],
        };
        assert!(matches!(
            frame_put_snapshot_body(&relay_meta, &over_blob),
            Err(SyncError::SizeCapExceeded { .. })
        ));

        assert!(matches!(
            open_envelope(
                &over_blob,
                "markdev-big",
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                "dev_rec",
                &recipient
            ),
            Err(SyncError::SizeCapExceeded { .. })
        ));
    }

    #[test]
    fn s3_and_three_way_merge_never_overwrite_existing_conflict_copies() {
        // NIT: conflict_copy_path never panics on short or non-ASCII hashes.
        let safe_short = conflict_copy_path("Note.md", "dev_1", "🚀");
        assert!(safe_short.ends_with(".md"));

        let base_text = "# Daily Note\nLine 1\nLine 2\nLine 3\n";
        let local_non_overlap = "# Daily Note (Edited Title)\nLine 1\nLine 2\nLine 3\n";
        let remote_non_overlap = "# Daily Note\nLine 1\nLine 2\nLine 3 (Footer Added)\n";

        let merged = try_three_way_merge(base_text, local_non_overlap, remote_non_overlap).unwrap();
        assert_eq!(
            merged,
            "# Daily Note (Edited Title)\nLine 1\nLine 2\nLine 3 (Footer Added)\n"
        );

        let base_dir = TempDir::new().unwrap();
        let remote_dir = TempDir::new().unwrap();
        let local_dir = TempDir::new().unwrap();

        fs::write(base_dir.path().join("Note.md"), base_text).unwrap();
        let (base_manifest, _) = scan_vault(base_dir.path()).unwrap();

        fs::write(
            local_dir.path().join("Note.md"),
            "# Daily Note\nLine 1 LOCAL EDIT\nLine 2\nLine 3\n",
        )
        .unwrap();
        fs::write(
            remote_dir.path().join("Note.md"),
            "# Daily Note\nLine 1 REMOTE EDIT\nLine 2\nLine 3\n",
        )
        .unwrap();

        let snap = pack_vault_incremental(
            remote_dir.path(),
            "notes",
            "snap_conflict",
            "snap_base",
            "dev_ipad",
            Some(&base_manifest),
        )
        .unwrap();

        let mut base_contents = BTreeMap::new();
        base_contents.insert("Note.md".to_string(), base_text.as_bytes().to_vec());

        // Pre-populate the base conflict copy path so S3 O_EXCL collision fallback is exercised!
        let first_conflict_name =
            conflict_copy_path("Note.md", "dev_ipad", &snap.upserted[0].blake3_hex);
        fs::write(
            local_dir.path().join(&first_conflict_name),
            "USER PREVIOUSLY EDITED CONFLICT COPY — MUST NOT BE OVERWRITTEN",
        )
        .unwrap();

        let report = apply_snapshot_to_vault(
            local_dir.path(),
            &snap,
            Some(&base_manifest),
            Some(&base_contents),
        )
        .unwrap();

        assert_eq!(report.conflicts.len(), 1);
        let conflict = &report.conflicts[0];
        assert_ne!(conflict.conflict_copy_path, first_conflict_name);
        assert!(conflict.conflict_copy_path.contains("-1.md"));

        // Original conflict copy was preserved completely untouched!
        assert_eq!(
            fs::read_to_string(local_dir.path().join(&first_conflict_name)).unwrap(),
            "USER PREVIOUSLY EDITED CONFLICT COPY — MUST NOT BE OVERWRITTEN"
        );
        // Local note preserved untouched, and new conflict copy has remote text.
        assert_eq!(
            fs::read_to_string(local_dir.path().join("Note.md")).unwrap(),
            "# Daily Note\nLine 1 LOCAL EDIT\nLine 2\nLine 3\n"
        );
        assert_eq!(
            fs::read_to_string(local_dir.path().join(&conflict.conflict_copy_path)).unwrap(),
            "# Daily Note\nLine 1 REMOTE EDIT\nLine 2\nLine 3\n"
        );
    }

    #[test]
    fn r1_duplicate_and_colliding_deltas_and_deleted_manifest_overlap_rejected() {
        use base64::engine::general_purpose::STANDARD;
        use base64::Engine;

        let data = b"hello";
        let b3 = blake3::hash(data).to_hex().to_string();
        let s2 = crate::auth::hex_encode(&sha2::Sha256::digest(data));
        let manifest = VaultManifest::from_entries(vec![ManifestEntry {
            path: "Note.md".to_string(),
            size: data.len() as u64,
            blake3_hex: b3.clone(),
            sha256_hex: s2.clone(),
        }]);
        let delta = SnapshotFileDelta {
            path: "Note.md".to_string(),
            blake3_hex: b3.clone(),
            sha256_hex: s2.clone(),
            content_b64: STANDARD.encode(data),
        };

        // 1. Duplicate delta rejected at decode_snapshot AND apply_snapshot_to_vault
        let dup_snap = VaultSnapshot {
            version: 1,
            vault_id: "v1".to_string(),
            snapshot_id: "s1".to_string(),
            parent_id: String::new(),
            sender_device_id: "dev_a".to_string(),
            manifest: manifest.clone(),
            upserted: vec![delta.clone(), delta.clone()],
            deleted: Vec::new(),
        };
        let raw_dup = serde_json::to_vec(&dup_snap).unwrap();
        assert!(matches!(
            decode_snapshot(&raw_dup),
            Err(SyncError::PathCollision(_))
        ));
        let tmp = TempDir::new().unwrap();
        assert!(matches!(
            apply_snapshot_to_vault(tmp.path(), &dup_snap, None, None),
            Err(SyncError::PathCollision(_))
        ));

        // 2. Casefold-colliding deltas rejected at decode_snapshot AND apply_snapshot_to_vault
        let mut delta_lower = delta.clone();
        delta_lower.path = "note.md".to_string();
        let collide_snap = VaultSnapshot {
            version: 1,
            vault_id: "v1".to_string(),
            snapshot_id: "s2".to_string(),
            parent_id: String::new(),
            sender_device_id: "dev_a".to_string(),
            manifest: manifest.clone(),
            upserted: vec![delta, delta_lower],
            deleted: Vec::new(),
        };
        let raw_col = serde_json::to_vec(&collide_snap).unwrap();
        assert!(matches!(
            decode_snapshot(&raw_col),
            Err(SyncError::PathCollision(_))
        ));
        assert!(matches!(
            apply_snapshot_to_vault(tmp.path(), &collide_snap, None, None),
            Err(SyncError::PathCollision(_))
        ));

        // 3. R5: Path in both deleted and manifest rejected
        let both_snap = VaultSnapshot {
            version: 1,
            vault_id: "v1".to_string(),
            snapshot_id: "s3".to_string(),
            parent_id: String::new(),
            sender_device_id: "dev_a".to_string(),
            manifest,
            upserted: Vec::new(),
            deleted: vec!["Note.md".to_string()],
        };
        let raw_both = serde_json::to_vec(&both_snap).unwrap();
        assert!(matches!(
            decode_snapshot(&raw_both),
            Err(SyncError::Malformed(
                "path listed in both deleted and manifest"
            ))
        ));
    }

    #[test]
    fn r1_r3_watermark_forks_parent_mismatch_and_persistence() {
        let make_snap = |id: &str, parent: &str| VaultSnapshot {
            version: 1,
            vault_id: "v1".to_string(),
            snapshot_id: id.to_string(),
            parent_id: parent.to_string(),
            sender_device_id: "dev_a".to_string(),
            manifest: VaultManifest::empty(),
            upserted: Vec::new(),
            deleted: Vec::new(),
        };

        let tmp = TempDir::new().unwrap();
        let wm_path = tmp.path().join("watermark.json");

        let mut wm = LaneWatermark::load(&wm_path).unwrap();
        wm.advance(1, &make_snap("snap_1", "")).unwrap();
        // Broken parent chain (unknown parent) rejected
        assert!(matches!(
            wm.advance(2, &make_snap("snap_2", "unknown_parent")),
            Err(SyncError::RollbackDetected(_))
        ));
        // Forking two children from the same known parent ("snap_1") succeeds!
        wm.advance(2, &make_snap("snap_2a", "snap_1")).unwrap();
        wm.advance(3, &make_snap("snap_2b", "snap_1")).unwrap();

        // Persist atomically and reload
        wm.save_atomic(&wm_path).unwrap();
        let reloaded = LaneWatermark::load(&wm_path).unwrap();
        assert_eq!(reloaded, wm);
        assert!(reloaded.known_snapshots.contains("snap_1"));
        assert!(reloaded.known_snapshots.contains("snap_2a"));
        assert!(reloaded.known_snapshots.contains("snap_2b"));
    }

    #[test]
    fn r1_spoofed_sender_unknown_expired_revoked_and_expected_parent_mismatch_rejected() {
        let id_sk = identity_key();
        let id_vk = id_sk.verifying_key();
        let dev_a = DeviceKeyPair::generate().unwrap();
        let dev_b = DeviceKeyPair::generate().unwrap();
        let cert_a = dev_a
            .issue_certificate(&id_sk, "dev_a", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let cert_b = dev_b
            .issue_certificate(&id_sk, "dev_b", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let expired_cert_a = dev_a
            .issue_certificate(&id_sk, "dev_a", CERT_ISSUED - 1000, CERT_ISSUED - 1)
            .unwrap();

        let certs = cert_map(&[cert_a.clone(), cert_b.clone()]);
        let meta = EnvelopeMeta {
            lane: "markdev-notes".to_string(),
            snapshot_id: "snap_1".to_string(),
            parent_id: "snap_0".to_string(),
        };

        // 1. Header claims sender = "dev_b", but signed by dev_a's key -> SignatureInvalid
        let spoofed_header = seal_envelope(
            "dev_b",
            &dev_a,
            &meta,
            std::slice::from_ref(&cert_b),
            &id_vk,
            NOW_SECS,
            &[],
            b"{}",
        )
        .unwrap();
        assert!(matches!(
            open_envelope(
                &spoofed_header,
                "markdev-notes",
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                "dev_b",
                &dev_b,
            ),
            Err(SyncError::SignatureInvalid(_))
        ));

        // 2. Inner snapshot claims sender_device_id = "dev_b" while envelope sender is "dev_a"
        let inner_spoof = VaultSnapshot {
            version: 1,
            vault_id: "notes".to_string(),
            snapshot_id: "snap_1".to_string(),
            parent_id: "snap_0".to_string(),
            sender_device_id: "dev_b".to_string(),
            manifest: VaultManifest::empty(),
            upserted: Vec::new(),
            deleted: Vec::new(),
        };
        let sealed_inner_spoof = seal_envelope(
            "dev_a",
            &dev_a,
            &meta,
            std::slice::from_ref(&cert_b),
            &id_vk,
            NOW_SECS,
            &[],
            &encode_snapshot(&inner_spoof).unwrap(),
        )
        .unwrap();
        let adapter_b = VaultSyncAdapter::new(paired_config("dev_b"), dev_b).unwrap();
        assert!(matches!(
            adapter_b.open_fetched_snapshot(
                "notes",
                "snap_1",
                Some("snap_0"),
                &sealed_inner_spoof,
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                None,
            ),
            Err(SyncError::RollbackDetected(_))
        ));

        // 3. Valid inner snapshot but expected_parent_id mismatch -> RollbackDetected
        let valid_snap = VaultSnapshot {
            sender_device_id: "dev_a".to_string(),
            ..inner_spoof
        };
        let sealed_valid = seal_envelope(
            "dev_a",
            &dev_a,
            &meta,
            std::slice::from_ref(&cert_b),
            &id_vk,
            NOW_SECS,
            &[],
            &encode_snapshot(&valid_snap).unwrap(),
        )
        .unwrap();
        assert!(matches!(
            adapter_b.open_fetched_snapshot(
                "notes",
                "snap_1",
                Some("different_parent"),
                &sealed_valid,
                &id_vk,
                &certs,
                NOW_SECS,
                &[],
                None,
            ),
            Err(SyncError::RollbackDetected(_))
        ));

        // 4. Unknown sender on open -> CertificateInvalid
        let only_b = cert_map(std::slice::from_ref(&cert_b));
        assert!(matches!(
            open_envelope(
                &sealed_valid,
                "markdev-notes",
                &id_vk,
                &only_b,
                NOW_SECS,
                &[],
                "dev_b",
                adapter_b.keys(),
            ),
            Err(SyncError::CertificateInvalid("unknown sender device"))
        ));

        // 5. Expired sender cert on open -> CertificateInvalid
        let expired_map = cert_map(&[expired_cert_a, cert_b.clone()]);
        assert!(matches!(
            open_envelope(
                &sealed_valid,
                "markdev-notes",
                &id_vk,
                &expired_map,
                NOW_SECS,
                &[],
                "dev_b",
                adapter_b.keys(),
            ),
            Err(SyncError::CertificateInvalid("expired or not yet valid"))
        ));

        // 6. Revoked sender on open -> CertificateInvalid
        assert!(matches!(
            open_envelope(
                &sealed_valid,
                "markdev-notes",
                &id_vk,
                &certs,
                NOW_SECS,
                &["dev_a".to_string()],
                "dev_b",
                adapter_b.keys(),
            ),
            Err(SyncError::CertificateInvalid("device revoked"))
        ));
    }

    #[test]
    fn r1_key_commitment_mismatch_fails_closed() {
        let id_sk = identity_key();
        let id_vk = id_sk.verifying_key();
        let sender = DeviceKeyPair::generate().unwrap();
        let recipient = DeviceKeyPair::generate().unwrap();
        let sender_cert = sender
            .issue_certificate(&id_sk, "dev_s", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let rec_cert = recipient
            .issue_certificate(&id_sk, "dev_r", CERT_ISSUED, CERT_EXPIRES)
            .unwrap();
        let certs = cert_map(&[sender_cert, rec_cert.clone()]);
        let meta = EnvelopeMeta {
            lane: "markdev-kc".to_string(),
            snapshot_id: "snap_kc".to_string(),
            parent_id: String::new(),
        };
        let mut sealed = seal_envelope(
            "dev_s",
            &sender,
            &meta,
            std::slice::from_ref(&rec_cert),
            &id_vk,
            NOW_SECS,
            &[],
            b"sensitive",
        )
        .unwrap();
        // Flip a byte inside header key_commitment (header starts with "MDVS" + 1 + sender + lane + snap + parent + u64 + u32)
        // Re-signing would fail signature first, so tampering header directly fails SignatureInvalid;
        // verify tampering any header byte fails closed before decryption.
        let kc_offset = 4 + 1 + (1 + 5) + (1 + 10) + (1 + 7) + 1 + 8 + 4;
        sealed[kc_offset] ^= 0xff;
        assert!(open_envelope(
            &sealed,
            "markdev-kc",
            &id_vk,
            &certs,
            NOW_SECS,
            &[],
            "dev_r",
            &recipient,
        )
        .is_err());
    }

    #[cfg(unix)]
    #[test]
    fn r1_s4_s8_symlinked_intermediate_dir_rejected_and_apply_partial_reports_progress() {
        use base64::engine::general_purpose::STANDARD;
        use base64::Engine;
        use std::os::unix::fs::symlink;

        let vault = TempDir::new().unwrap();
        let outside = TempDir::new().unwrap();
        symlink(outside.path(), vault.path().join("escaped")).unwrap();

        let ok_bytes = b"safe note";
        let ok_b3 = blake3::hash(ok_bytes).to_hex().to_string();
        let ok_s2 = crate::auth::hex_encode(&sha2::Sha256::digest(ok_bytes));
        let bad_bytes = b"should never escape";
        let bad_b3 = blake3::hash(bad_bytes).to_hex().to_string();
        let bad_s2 = crate::auth::hex_encode(&sha2::Sha256::digest(bad_bytes));

        let manifest = VaultManifest::from_entries(vec![
            ManifestEntry {
                path: "Good.md".to_string(),
                size: ok_bytes.len() as u64,
                blake3_hex: ok_b3.clone(),
                sha256_hex: ok_s2.clone(),
            },
            ManifestEntry {
                path: "escaped/pwn.md".to_string(),
                size: bad_bytes.len() as u64,
                blake3_hex: bad_b3.clone(),
                sha256_hex: bad_s2.clone(),
            },
        ]);
        let snap = VaultSnapshot {
            version: 1,
            vault_id: "v1".to_string(),
            snapshot_id: "s_sym".to_string(),
            parent_id: String::new(),
            sender_device_id: "dev_a".to_string(),
            manifest,
            upserted: vec![
                SnapshotFileDelta {
                    path: "Good.md".to_string(),
                    blake3_hex: ok_b3,
                    sha256_hex: ok_s2,
                    content_b64: STANDARD.encode(ok_bytes),
                },
                SnapshotFileDelta {
                    path: "escaped/pwn.md".to_string(),
                    blake3_hex: bad_b3,
                    sha256_hex: bad_s2,
                    content_b64: STANDARD.encode(bad_bytes),
                },
            ],
            deleted: Vec::new(),
        };

        let err = apply_snapshot_to_vault(vault.path(), &snap, None, None).unwrap_err();
        match err {
            SyncError::ApplyPartial { report, cause } => {
                assert_eq!(report.written, vec!["Good.md".to_string()]);
                assert!(matches!(*cause, SyncError::SymlinkRejected(_)));
            }
            other => panic!("expected ApplyPartial(SymlinkRejected), got {other:?}"),
        }
        // Outside directory must remain completely untouched!
        assert!(!outside.path().join("pwn.md").exists());
    }

    #[test]
    fn r4_r5_unsyncable_local_files_are_skipped_without_aborting_vault_scan() {
        let vault = TempDir::new().unwrap();
        fs::write(vault.path().join("Valid.md"), "# Valid\n").unwrap();
        fs::write(vault.path().join("Meeting: notes.md"), "# Colon\n").unwrap();
        fs::write(vault.path().join("con.md"), "# Reserved\n").unwrap();
        fs::write(vault.path().join("CONIN$.md"), "# Reserved2\n").unwrap();
        // HFS+ ignorable code point in `.g\u{200c}it`
        assert!(matches!(
            validate_vault_rel_path(".g\u{200c}it/config"),
            Err(SyncError::PathTraversal(_))
        ));
        assert!(matches!(
            validate_vault_rel_path("COM\u{00b9}.md"),
            Err(SyncError::PathTraversal(_))
        ));

        let scan = scan_vault_detailed(vault.path()).unwrap();
        assert_eq!(scan.manifest.entries.len(), 1);
        assert_eq!(scan.manifest.entries[0].path, "Valid.md");
        assert_eq!(scan.unsyncable.len(), 3);
    }
}
