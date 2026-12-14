//! Two-phase atomic cross-file find and replace for the vault.
//!
//! Phase 1 computes every replacement in memory, validates containment under
//! the vault root, and stages every changed file to a unique sibling temporary.
//! If any preflight or staging step fails, every staged temporary is removed
//! and zero live files are modified.
//!
//! Phase 2 commits each staged file atomically via `rename(2)`, updates the
//! in-memory vault notes for every committed file, records any commit failures
//! honestly, and re-indexes the vault.

use std::collections::{HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::index::{validated_relative_path, Vault, DEFAULT_MAX_NOTE_BYTES};
use super::rename::{commit_staged_write, existing_regular_file, stage_atomic_write};
use super::search::{compile_matcher, expand_replacement, note_matches_filters, VaultSearchQuery};

/// Request for a cross-file replace operation across the vault.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultReplaceRequest {
    pub query: VaultSearchQuery,
    pub replacement: String,
    /// Optional explicit allowlist of vault-relative paths to replace in.
    #[serde(default)]
    pub included_paths: Option<Vec<String>>,
    /// Vault-relative paths excluded by the user from replacement.
    #[serde(default)]
    pub excluded_paths: Vec<String>,
    /// Specific UTF-16 match offsets excluded by the user, keyed by vault-relative path.
    #[serde(default)]
    pub excluded_offsets: HashMap<String, Vec<u32>>,
}

/// Result of a cross-file replace operation.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultReplaceOutcome {
    pub replaced_files: u32,
    pub replaced_matches: u32,
    pub skipped_files: Vec<String>,
    pub failed_files: Vec<String>,
    pub complete: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

struct StagedReplace {
    index: usize,
    relative_path: String,
    disk_path: PathBuf,
    temporary: PathBuf,
    text: String,
    matches: u32,
}

impl Vault {
    /// Replaces matches across the vault using a two-phase atomic write engine.
    pub fn replace_in_vault(&mut self, request: &VaultReplaceRequest) -> VaultReplaceOutcome {
        self.replace_in_vault_with_commit(request, commit_staged_write)
    }

    fn replace_in_vault_with_commit<F>(
        &mut self,
        request: &VaultReplaceRequest,
        mut commit: F,
    ) -> VaultReplaceOutcome
    where
        F: FnMut(&Path, &Path) -> io::Result<()>,
    {
        let matcher = match compile_matcher(&request.query) {
            Ok(Some(matcher)) => matcher,
            Ok(None) => {
                return VaultReplaceOutcome {
                    complete: true,
                    ..VaultReplaceOutcome::default()
                };
            }
            Err(error) => {
                return VaultReplaceOutcome {
                    complete: false,
                    error: Some(error),
                    ..VaultReplaceOutcome::default()
                };
            }
        };

        let Ok(root) = std::fs::canonicalize(&self.root) else {
            return VaultReplaceOutcome {
                complete: false,
                error: Some("The vault folder could not be resolved.".to_string()),
                ..VaultReplaceOutcome::default()
            };
        };
        if !std::fs::symlink_metadata(&root)
            .ok()
            .is_some_and(|metadata| metadata.file_type().is_dir())
        {
            return VaultReplaceOutcome {
                complete: false,
                error: Some("The vault root is not a directory.".to_string()),
                ..VaultReplaceOutcome::default()
            };
        }

        let included: Option<HashSet<&str>> = request
            .included_paths
            .as_ref()
            .map(|paths| paths.iter().map(String::as_str).collect());
        let excluded: HashSet<&str> = request.excluded_paths.iter().map(String::as_str).collect();

        // Phase 1a: compute replacements in memory and preflight every target path.
        let mut planned: Vec<(usize, String, PathBuf, String, u32)> = Vec::new();
        let mut skipped_files: Vec<String> = Vec::new();
        let mut failed_files: Vec<String> = Vec::new();

        for (index, note) in self.notes.iter().enumerate() {
            if excluded.contains(note.path.as_str()) {
                continue;
            }
            if let Some(ref allowed) = included {
                if !allowed.contains(note.path.as_str()) {
                    continue;
                }
            }
            if !note_matches_filters(note, &request.query) {
                continue;
            }

            let excluded_for_note: HashSet<u32> = request
                .excluded_offsets
                .get(&note.path)
                .map(|offsets| offsets.iter().copied().collect())
                .unwrap_or_default();

            let (new_text, count) = apply_replacements_to_note(
                &note.text,
                &matcher,
                &request.replacement,
                request.query.regex,
                &excluded_for_note,
            );
            if count == 0 {
                continue;
            }
            if new_text.len() > DEFAULT_MAX_NOTE_BYTES {
                skipped_files.push(note.path.clone());
                continue;
            }
            let Some(relative) = validated_relative_path(&note.path) else {
                failed_files.push(note.path.clone());
                continue;
            };
            let Some(disk_path) = existing_regular_file(&root, relative) else {
                failed_files.push(note.path.clone());
                continue;
            };
            planned.push((index, note.path.clone(), disk_path, new_text, count));
        }

        if !failed_files.is_empty() {
            return VaultReplaceOutcome {
                replaced_files: 0,
                replaced_matches: 0,
                skipped_files,
                failed_files,
                complete: false,
                error: Some("One or more target files could not be verified safely.".to_string()),
            };
        }

        // Phase 1b: stage every write to a unique sibling temporary before committing any.
        let mut staged: Vec<StagedReplace> = Vec::with_capacity(planned.len());
        for (index, relative_path, disk_path, text, matches) in planned {
            match stage_atomic_write(&disk_path, &text) {
                Ok(temporary) => {
                    staged.push(StagedReplace {
                        index,
                        relative_path,
                        disk_path,
                        temporary,
                        text,
                        matches,
                    });
                }
                Err(error) => {
                    eprintln!(
                        "markdev: could not stage vault replace for {}: {error}",
                        disk_path.display()
                    );
                    for item in &staged {
                        let _ = std::fs::remove_file(&item.temporary);
                    }
                    failed_files.push(relative_path);
                    return VaultReplaceOutcome {
                        replaced_files: 0,
                        replaced_matches: 0,
                        skipped_files,
                        failed_files,
                        complete: false,
                        error: Some(format!("Could not stage replacement: {error}")),
                    };
                }
            }
        }

        // Phase 2: commit each staged temporary atomically.
        let mut outcome = VaultReplaceOutcome {
            replaced_files: 0,
            replaced_matches: 0,
            skipped_files,
            failed_files: Vec::new(),
            complete: true,
            error: None,
        };

        for item in staged {
            if let Err(error) = commit(&item.temporary, &item.disk_path) {
                eprintln!(
                    "markdev: could not commit vault replace for {}: {error}",
                    item.disk_path.display()
                );
                let _ = std::fs::remove_file(&item.temporary);
                outcome.failed_files.push(item.relative_path);
                outcome.complete = false;
                continue;
            }
            self.notes[item.index].text = item.text;
            outcome.replaced_files = outcome.replaced_files.saturating_add(1);
            outcome.replaced_matches = outcome.replaced_matches.saturating_add(item.matches);
        }

        if outcome.replaced_files > 0 {
            self.reindex();
        }
        if !outcome.skipped_files.is_empty() {
            outcome.complete = false;
        }
        outcome
    }
}

/// Applies non-excluded regex/literal replacements to one note, returning the
/// rewritten text and the number of replaced occurrences.
fn apply_replacements_to_note(
    text: &str,
    matcher: &regex::Regex,
    replacement: &str,
    is_regex: bool,
    excluded_offsets: &HashSet<u32>,
) -> (String, u32) {
    let mut output = String::with_capacity(text.len());
    let mut last_byte = 0usize;
    let mut utf16_cursor = 0u32;
    let mut replaced = 0u32;

    for captures in matcher.captures_iter(text) {
        let Some(matched) = captures.get(0) else {
            continue;
        };
        let start = matched.start();
        let end = matched.end();
        if start < last_byte {
            continue;
        }
        utf16_cursor =
            utf16_cursor.saturating_add(text[last_byte..start].encode_utf16().count() as u32);
        let match_utf16_offset = utf16_cursor;

        output.push_str(&text[last_byte..start]);
        if excluded_offsets.contains(&match_utf16_offset) {
            output.push_str(&text[start..end]);
        } else {
            let expanded = expand_replacement(&captures, replacement, is_regex);
            output.push_str(&expanded);
            replaced = replaced.saturating_add(1);
        }
        utf16_cursor = utf16_cursor.saturating_add(text[start..end].encode_utf16().count() as u32);
        last_byte = end;
    }

    if replaced == 0 {
        return (String::new(), 0);
    }
    output.push_str(&text[last_byte..]);
    (output, replaced)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::fs;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_DIR_SEQ: AtomicU64 = AtomicU64::new(0);

    fn temp_vault(files: &[(&str, &str)]) -> (PathBuf, Vault) {
        let seq = TEST_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
        let root =
            std::env::temp_dir().join(format!("markdev-replace-test-{}-{seq}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        for (rel, body) in files {
            let full = root.join(rel);
            if let Some(parent) = full.parent() {
                fs::create_dir_all(parent).unwrap();
            }
            fs::write(&full, body).unwrap();
        }
        let vault = Vault::open(&root);
        (root, vault)
    }

    #[test]
    fn replaces_across_multiple_notes_respecting_exclusions() {
        let (root, mut vault) = temp_vault(&[
            ("a.md", "# A\nVaultIndex one\nVaultIndex two\n"),
            ("b.md", "# B\nVaultIndex three\n"),
            ("skip.md", "# Skip\nVaultIndex four\n"),
        ]);

        // Find the UTF-16 offset of the second VaultIndex in a.md.
        let second_offset = "# A\nVaultIndex one\n".encode_utf16().count() as u32;
        let mut excluded_offsets = HashMap::new();
        excluded_offsets.insert("a.md".to_string(), vec![second_offset]);

        let request = VaultReplaceRequest {
            query: VaultSearchQuery {
                query: "VaultIndex".to_string(),
                case_sensitive: true,
                whole_word: true,
                ..VaultSearchQuery::default()
            },
            replacement: "WorkspaceIndex".to_string(),
            included_paths: None,
            excluded_paths: vec!["skip.md".to_string()],
            excluded_offsets,
        };

        let outcome = vault.replace_in_vault(&request);
        assert!(outcome.complete);
        assert_eq!(outcome.replaced_files, 2);
        assert_eq!(outcome.replaced_matches, 2);
        assert!(outcome.failed_files.is_empty());

        assert_eq!(
            fs::read_to_string(root.join("a.md")).unwrap(),
            "# A\nWorkspaceIndex one\nVaultIndex two\n"
        );
        assert_eq!(
            fs::read_to_string(root.join("b.md")).unwrap(),
            "# B\nWorkspaceIndex three\n"
        );
        assert_eq!(
            fs::read_to_string(root.join("skip.md")).unwrap(),
            "# Skip\nVaultIndex four\n"
        );

        // Vault index should reflect updated contents immediately.
        let after = vault.search_structured(&VaultSearchQuery {
            query: "WorkspaceIndex".to_string(),
            ..VaultSearchQuery::default()
        });
        assert_eq!(after.total_matches, 2);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn regex_capture_group_replacement_works() {
        let (root, mut vault) = temp_vault(&[("doc.md", "fn foo_bar() and fn baz_qux()\n")]);
        let request = VaultReplaceRequest {
            query: VaultSearchQuery {
                query: r"fn ([a-z]+)_([a-z]+)".to_string(),
                regex: true,
                ..VaultSearchQuery::default()
            },
            replacement: "func ${2}_${1}".to_string(),
            ..VaultReplaceRequest::default()
        };

        let outcome = vault.replace_in_vault(&request);
        assert!(outcome.complete);
        assert_eq!(outcome.replaced_files, 1);
        assert_eq!(outcome.replaced_matches, 2);
        assert_eq!(
            fs::read_to_string(root.join("doc.md")).unwrap(),
            "func bar_foo() and func qux_baz()\n"
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn commit_failure_reports_partial_without_corrupting_failed_file() {
        let (root, mut vault) = temp_vault(&[("a.md", "needle in a\n"), ("b.md", "needle in b\n")]);

        let request = VaultReplaceRequest {
            query: VaultSearchQuery {
                query: "needle".to_string(),
                ..VaultSearchQuery::default()
            },
            replacement: "pin".to_string(),
            ..VaultReplaceRequest::default()
        };

        let outcome = vault.replace_in_vault_with_commit(&request, |tmp, dst| {
            if dst.file_name().and_then(|n| n.to_str()) == Some("b.md") {
                Err(io::Error::new(io::ErrorKind::PermissionDenied, "denied"))
            } else {
                commit_staged_write(tmp, dst)
            }
        });

        assert!(!outcome.complete);
        assert_eq!(outcome.replaced_files, 1);
        assert_eq!(outcome.failed_files, vec!["b.md".to_string()]);
        assert_eq!(fs::read_to_string(root.join("a.md")).unwrap(), "pin in a\n");
        assert_eq!(
            fs::read_to_string(root.join("b.md")).unwrap(),
            "needle in b\n"
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn invalid_regex_returns_error_without_touching_disk() {
        let (root, mut vault) = temp_vault(&[("a.md", "hello\n")]);
        let request = VaultReplaceRequest {
            query: VaultSearchQuery {
                query: "[unclosed".to_string(),
                regex: true,
                ..VaultSearchQuery::default()
            },
            replacement: "world".to_string(),
            ..VaultReplaceRequest::default()
        };

        let outcome = vault.replace_in_vault(&request);
        assert!(!outcome.complete);
        assert!(outcome.error.is_some());
        assert_eq!(outcome.replaced_files, 0);
        assert_eq!(fs::read_to_string(root.join("a.md")).unwrap(), "hello\n");
        let _ = fs::remove_dir_all(&root);
    }
}
