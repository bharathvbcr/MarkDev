//! Two-phase atomic cross-file find and replace for the vault.
//!
//! Phase 1 reads every previewed file from disk (bounded), refuses any whose
//! text is no longer the text the preview searched, computes its replacements
//! with the preview's own matcher, validates containment under the vault
//! root, and stages every changed file to a unique sibling temporary.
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

use std::ops::ControlFlow;

use super::index::{
    read_regular_file, validated_relative_path, ReadRegularFile, Vault, DEFAULT_MAX_NOTE_BYTES,
};
use super::rename::{commit_staged_write, existing_regular_file, stage_atomic_write};
use super::search::{
    compile_matcher, expand_replacement, for_each_line_match, note_matches_filters,
    text_fingerprint, VaultSearchQuery,
};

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
    /// The [`VaultSearchFileGroup::fingerprint`](super::search::VaultSearchFileGroup)
    /// of every file the preview showed, keyed by vault-relative path. Only
    /// these files are touched, and only while their disk text still has
    /// this fingerprint: a file the reader was not shown, or that changed
    /// after they were shown it, is never rewritten.
    #[serde(default)]
    pub expected_fingerprints: HashMap<String, String>,
}

/// Result of a cross-file replace operation.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct VaultReplaceOutcome {
    pub replaced_files: u32,
    pub replaced_matches: u32,
    pub skipped_files: Vec<String>,
    /// Files whose disk text no longer matched the preview, left untouched.
    #[serde(default)]
    pub stale_files: Vec<String>,
    pub failed_files: Vec<String>,
    pub complete: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

struct StagedReplace {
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

        let Ok(root) = std::fs::canonicalize(self.snapshot.root()) else {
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

        // Phase 1a: read each previewed file from disk, prove it is still the
        // text the preview searched, and compute its replacements from that.
        let mut planned: Vec<(String, PathBuf, String, u32)> = Vec::new();
        let mut skipped_files: Vec<String> = Vec::new();
        let mut stale_files: Vec<String> = Vec::new();
        let mut failed_files: Vec<String> = Vec::new();

        for note in self.snapshot.notes() {
            if excluded.contains(note.path.as_str()) {
                continue;
            }
            if let Some(ref allowed) = included {
                if !allowed.contains(note.path.as_str()) {
                    continue;
                }
            }
            let Some(expected) = request.expected_fingerprints.get(&note.path) else {
                continue;
            };
            if !note_matches_filters(note.as_ref(), &request.query) {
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
            let disk_text = match read_regular_file(&disk_path, DEFAULT_MAX_NOTE_BYTES, usize::MAX) {
                Ok(ReadRegularFile::Text(text)) => text,
                Ok(ReadRegularFile::OversizedNote | ReadRegularFile::TotalBudgetExceeded) => {
                    skipped_files.push(note.path.clone());
                    continue;
                }
                Err(_) => {
                    failed_files.push(note.path.clone());
                    continue;
                }
            };
            if text_fingerprint(&disk_text) != *expected {
                stale_files.push(note.path.clone());
                continue;
            }

            let excluded_for_note: HashSet<u32> = request
                .excluded_offsets
                .get(&note.path)
                .map(|offsets| offsets.iter().copied().collect())
                .unwrap_or_default();

            let (new_text, count) = apply_replacements_to_note(
                &disk_text,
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
            planned.push((note.path.clone(), disk_path, new_text, count));
        }

        if !failed_files.is_empty() {
            return VaultReplaceOutcome {
                replaced_files: 0,
                replaced_matches: 0,
                skipped_files,
                stale_files,
                failed_files,
                complete: false,
                error: Some("One or more target files could not be verified safely.".to_string()),
            };
        }

        // Phase 1b: stage every write to a unique sibling temporary before committing any.
        let mut staged: Vec<StagedReplace> = Vec::with_capacity(planned.len());
        for (relative_path, disk_path, text, matches) in planned {
            match stage_atomic_write(&disk_path, &text) {
                Ok(temporary) => {
                    staged.push(StagedReplace {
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
                        stale_files,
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
            stale_files,
            failed_files: Vec::new(),
            complete: true,
            error: None,
        };

        let mut index_updates: Vec<(String, String)> = Vec::with_capacity(staged.len());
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
            index_updates.push((item.relative_path, item.text));
            outcome.replaced_files = outcome.replaced_files.saturating_add(1);
            outcome.replaced_matches = outcome.replaced_matches.saturating_add(item.matches);
        }

        // Through the batch path, which re-parses each note and keeps the
        // reverse indexes consistent; a note's text is never swapped in place.
        self.apply_batch(index_updates, Vec::new());
        if !outcome.skipped_files.is_empty() || !outcome.stale_files.is_empty() {
            outcome.complete = false;
        }
        outcome
    }
}

/// Applies non-excluded replacements to one note, returning the rewritten
/// text and the number of replaced occurrences. Matches come from
/// [`for_each_line_match`], the preview's own matcher, so the offsets the
/// reader excluded are the offsets found here.
fn apply_replacements_to_note(
    text: &str,
    matcher: &regex::Regex,
    replacement: &str,
    is_regex: bool,
    excluded_offsets: &HashSet<u32>,
) -> (String, u32) {
    let mut output = String::with_capacity(text.len());
    let mut last_byte = 0usize;
    let mut replaced = 0u32;

    let _ = for_each_line_match(text, matcher, |found| {
        let matched = found.matched();
        let start = found.line_start_byte + matched.start();
        let end = found.line_start_byte + matched.end();
        let offset = found
            .line_start_utf16
            .saturating_add(found.line_text[..matched.start()].encode_utf16().count() as u32);
        output.push_str(&text[last_byte..start]);
        if excluded_offsets.contains(&offset) {
            output.push_str(&text[start..end]);
        } else {
            output.push_str(&expand_replacement(&found.captures, replacement, is_regex));
            replaced = replaced.saturating_add(1);
        }
        last_byte = end;
        ControlFlow::Continue(())
    });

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

    /// The request as the panel sends it: carrying the fingerprint of every
    /// file the preview showed.
    fn previewed(vault: &Vault, mut request: VaultReplaceRequest) -> VaultReplaceRequest {
        let preview = vault.search_structured(&request.query);
        request.expected_fingerprints = preview
            .files
            .into_iter()
            .map(|group| (group.path, group.fingerprint))
            .collect();
        request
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
            expected_fingerprints: HashMap::new(),
        };

        let request = previewed(&vault, request);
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

        let request = previewed(&vault, request);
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

        let request = previewed(&vault, request);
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

        let request = previewed(&vault, request);
        let outcome = vault.replace_in_vault(&request);
        assert!(!outcome.complete);
        assert!(outcome.error.is_some());
        assert_eq!(outcome.replaced_files, 0);
        assert_eq!(fs::read_to_string(root.join("a.md")).unwrap(), "hello\n");
        let _ = fs::remove_dir_all(&root);
    }

    fn needle_request(query: &str) -> VaultReplaceRequest {
        VaultReplaceRequest {
            query: VaultSearchQuery {
                query: query.to_string(),
                ..VaultSearchQuery::default()
            },
            replacement: "pin".to_string(),
            ..VaultReplaceRequest::default()
        }
    }

    #[test]
    fn a_file_edited_on_disk_after_the_preview_is_left_alone() {
        let (root, mut vault) = temp_vault(&[("a.md", "needle a\n"), ("b.md", "needle b\n")]);
        let request = previewed(&vault, needle_request("needle"));
        // An external edit the watcher has not delivered: the index still
        // holds the old text, and the preview was computed from it.
        fs::write(root.join("b.md"), "needle b\nand a line someone added\n").unwrap();

        let outcome = vault.replace_in_vault(&request);

        assert_eq!(outcome.replaced_files, 1);
        assert_eq!(outcome.stale_files, vec!["b.md".to_string()]);
        assert!(!outcome.complete);
        assert_eq!(fs::read_to_string(root.join("a.md")).unwrap(), "pin a\n");
        assert_eq!(
            fs::read_to_string(root.join("b.md")).unwrap(),
            "needle b\nand a line someone added\n"
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn unsaved_editor_text_in_the_index_is_never_written_to_disk() {
        let (root, mut vault) = temp_vault(&[("a.md", "needle on disk\n")]);
        // The editor pushes its buffer into the index on every keystroke;
        // that buffer is not what the file holds.
        vault.update("a.md", "needle typed but not saved\n");
        let request = previewed(&vault, needle_request("needle"));

        let outcome = vault.replace_in_vault(&request);

        assert_eq!(outcome.replaced_files, 0);
        assert_eq!(outcome.stale_files, vec!["a.md".to_string()]);
        assert_eq!(
            fs::read_to_string(root.join("a.md")).unwrap(),
            "needle on disk\n"
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn replace_changes_exactly_what_the_preview_listed() {
        let (root, mut vault) = temp_vault(&[
            ("crlf.md", "foo\r\nbar\r\n"),
            ("span.md", "foo\nbar\n"),
        ]);
        let request = previewed(
            &vault,
            VaultReplaceRequest {
                query: VaultSearchQuery {
                    query: r"foo$|foo\nbar".to_string(),
                    regex: true,
                    ..VaultSearchQuery::default()
                },
                replacement: "baz".to_string(),
                ..VaultReplaceRequest::default()
            },
        );
        let preview = vault.search_structured(&request.query);

        let outcome = vault.replace_in_vault(&request);

        assert_eq!(outcome.replaced_matches, preview.total_matches);
        assert_eq!(
            fs::read_to_string(root.join("crlf.md")).unwrap(),
            "baz\r\nbar\r\n",
            "`$` before a CRLF is a match in the preview, so it is one here"
        );
        assert_eq!(
            fs::read_to_string(root.join("span.md")).unwrap(),
            "baz\nbar\n",
            "no match may span a line break the preview never showed spanned"
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn a_file_the_preview_never_showed_is_never_touched() {
        let (root, mut vault) = temp_vault(&[("a.md", "needle a\n"), ("b.md", "needle b\n")]);
        let mut request = previewed(&vault, needle_request("needle"));
        request.expected_fingerprints.remove("b.md");

        let outcome = vault.replace_in_vault(&request);

        assert_eq!(outcome.replaced_files, 1);
        assert_eq!(fs::read_to_string(root.join("b.md")).unwrap(), "needle b\n");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn the_index_reparses_a_replaced_note() {
        let (root, mut vault) = temp_vault(&[("a.md", "#draft needle\n")]);
        let request = previewed(
            &vault,
            VaultReplaceRequest {
                query: VaultSearchQuery {
                    query: "#draft".to_string(),
                    ..VaultSearchQuery::default()
                },
                replacement: "#final".to_string(),
                ..VaultReplaceRequest::default()
            },
        );

        let outcome = vault.replace_in_vault(&request);

        assert_eq!(outcome.replaced_files, 1);
        assert_eq!(vault.note("a.md").unwrap().tags, vec!["final".to_string()]);
        let _ = fs::remove_dir_all(&root);
    }
}
