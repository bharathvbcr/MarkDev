//! Renaming and moving notes with the links that point at them.
//!
//! A rename that leaves every `[[Old Name]]` behind is how a link graph
//! rots: the links still *look* right, the panel calls them broken, and the
//! reader has no idea which of the two is lying. The rewrite here answers to
//! the vault's own resolution rules — a target is rewritten only when this
//! index resolves it to the note being moved, so same-stem notes elsewhere
//! keep their links.

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::ops::Range;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use super::index::{
    fold_vault_path, normalize_markdown_target, parent_dir, validated_relative_path, NoteId, Vault,
    DEFAULT_MAX_NOTE_BYTES,
};
use super::note::{
    has_markdown_extension, has_url_scheme, percent_decode_once, stem, strip_markdown_extension,
};
use markdev_md::model::{BlockKind, SpanKind, Utf16Mapper};
use markdev_md::parse_checked;

/// Byte ranges of a document holding code or machine-read text, not prose.
///
/// A rename rewrites *links* — and only links. Fenced code blocks, indented
/// code, inline code spans, math and Mermaid sources, and frontmatter all
/// contain text that merely looks like `[x](Note.md)` or `[[Note]]`; it is
/// sample content the reader marked as literal, and editing it is silent
/// data corruption. Ranges come from the canonical parse rather than a
/// second fence scanner, so what this protects is exactly what the editor
/// renders as code — one owner per behaviour.
#[derive(Debug, Clone, Default)]
pub struct ProtectedRanges(Vec<Range<usize>>);

impl ProtectedRanges {
    /// Protects nothing — for callers rewriting structure-free text.
    pub fn none() -> Self {
        Self(Vec::new())
    }

    /// Derives protection from the same parse the editor uses.
    ///
    /// The parser reports UTF-16 offsets; the scanner works in bytes, so
    /// every range crosses `Utf16Mapper` on the way in.
    pub fn for_document(source: &str) -> Self {
        let Ok(parsed) = parse_checked(source) else {
            // A rename may only touch prose the canonical parser classified.
            // Refusing a parse therefore protects the whole note; treating it
            // as an empty model would rewrite code-like or malformed source
            // while claiming a complete transaction.
            // Bound first: `vec![0..n]` trips `single_range_in_vec_init`,
            // whose suggested rewrite collects a `Vec<usize>` of every offset
            // — a different type, and megabytes of it. One range covering the
            // whole note is exactly what is meant.
            let whole_note = 0..source.len();
            return Self(vec![whole_note]);
        };
        let mapper = Utf16Mapper::new(source);
        let mut ranges: Vec<Range<usize>> = Vec::new();

        for block in &parsed.blocks {
            let protected = block.kind == BlockKind::CodeBlock as u16
                || block.kind == BlockKind::MermaidBlock as u16
                || block.kind == BlockKind::MathBlock as u16
                || block.kind == BlockKind::Frontmatter as u16;
            if protected && block.end > block.start {
                ranges.push(mapper.to_byte(block.start)..mapper.to_byte(block.end));
            }
        }
        for span in &parsed.spans {
            if span.kind == SpanKind::InlineCode as u16 && span.end > span.start {
                ranges.push(mapper.to_byte(span.start)..mapper.to_byte(span.end));
            }
        }

        // The parse yields document-order, mostly disjoint ranges; sort and
        // merge so `is_protected` can binary-search. Overlap between an
        // inline span and its enclosing block would otherwise be harmless,
        // but merging keeps the invariant explicit.
        ranges.sort_by_key(|range| range.start);
        let mut merged: Vec<Range<usize>> = Vec::with_capacity(ranges.len());
        for range in ranges {
            match merged.last_mut() {
                Some(last) if range.start <= last.end => last.end = last.end.max(range.end),
                _ => merged.push(range),
            }
        }
        Self(merged)
    }

    /// Whether `position` falls inside any protected region.
    ///
    /// A token starting exactly at a region's end is *not* protected: the
    /// boundary belongs to the live document.
    fn covers(&self, position: usize) -> bool {
        let index = self.0.partition_point(|range| range.end <= position);
        self.0
            .get(index)
            .is_some_and(|range| range.start <= position)
    }
}

/// The result of a successful rename.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct RenameOutcome {
    /// Notes whose text was rewritten (the moved note itself excluded).
    pub rewritten_notes: u32,
    /// Individual link occurrences rewritten across those notes.
    pub rewritten_links: u32,
    /// Rewrites that could not be committed after the source had moved.
    pub failed_rewrites: u32,
    /// False whenever any planned rewrite failed after the move.
    pub complete: bool,
}

struct StagedRewrite {
    note_path: String,
    path: PathBuf,
    temporary: PathBuf,
    text: String,
    links: u32,
}

impl Vault {
    /// Moves the note at `from` to `to`, rewriting every link that resolved
    /// to it, and re-indexes.
    ///
    /// The file is moved first; only then is the vault updated in memory. A
    /// failed move therefore leaves the index exactly as it was — reporting
    /// "renamed" while the file stayed put would be worse than refusing.
    ///
    /// Returns `None` when `from` is not a known note or the destination is
    /// taken, so callers can surface a real message instead of guessing.
    pub fn rename_note(&mut self, from: &str, to: &str) -> Option<RenameOutcome> {
        self.rename_note_with_commit(from, to, commit_staged_write)
    }

    fn rename_note_with_commit<F>(
        &mut self,
        from: &str,
        to: &str,
        mut commit: F,
    ) -> Option<RenameOutcome>
    where
        F: FnMut(&Path, &Path) -> io::Result<()>,
    {
        let from_relative = validated_relative_path(from)?;
        let to_relative = validated_relative_path(to)?;
        let source_id = *self.snapshot.by_path.get(from)?;
        let source_text = self.snapshot.note_by_id(source_id)?.text.clone();
        if from == to
            || self
                .snapshot
                .by_path
                .iter()
                .any(|(path, &id)| id != source_id && path.eq_ignore_ascii_case(to))
        {
            return None;
        }
        let root = std::fs::canonicalize(self.snapshot.root()).ok()?;
        if !std::fs::symlink_metadata(&root)
            .ok()
            .is_some_and(|metadata| metadata.file_type().is_dir())
        {
            return None;
        }
        let from_disk = existing_regular_file(&root, from_relative)?;
        let to_disk = root.join(to_relative);

        // The index cannot referee this: it stores exact-case paths, and the
        // filesystem may be case-insensitive — asking it to move
        // `Notes/A.md` onto indexed `Work/a.md` by renaming to `Work/A.md`
        // would overwrite a note the index still believes exists. The
        // *filesystem* is the authority on whether anything is already there.
        // A case-only rename of the file onto itself (`A.md` → `a.md`) is
        // allowed through: same directory entry, nothing to lose.
        let destination_is_source = match std::fs::symlink_metadata(&to_disk) {
            Ok(metadata) => {
                if metadata.file_type().is_symlink() || !metadata.file_type().is_file() {
                    return None;
                }
                let same_file = std::fs::canonicalize(&to_disk)
                    .ok()
                    .is_some_and(|destination| destination == from_disk);
                if !same_file {
                    return None;
                }
                true
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => false,
            Err(_) => return None,
        };

        let old_stem = stem(from);
        let new_stem = stem(to);
        let new_path = without_extension(to);

        // When another note answers to the same stem the move will leave
        // behind, rewriting `[[Roadmap]]` to `[[Roadmap]]`'s twin would point
        // readers at whichever note resolution happens to prefer. Such links
        // are rewritten to the destination's full path instead — longer, but
        // unambiguous by construction.
        let stem_ambushed = self
            .snapshot
            .by_path
            .iter()
            .any(|(path, &id)| id != source_id && stem(path).eq_ignore_ascii_case(&new_stem));

        // Collected first against immutable state, applied after: the
        // rewrite consults `lookup`, which reads this very index, and a
        // mutation mid-scan would be the index answering questions about a
        // half-renamed world.
        let mut edits: Vec<(String, PathBuf, String, u32)> = Vec::new();
        for note in self.snapshot.notes() {
            let Some(&id) = self.snapshot.by_path.get(note.path.as_str()) else {
                continue;
            };
            if id == source_id {
                continue;
            }

            let mut resolve_wiki = |written: &str| -> Option<String> {
                if self.lookup(written) != Some(source_id) {
                    return None;
                }
                if written.eq_ignore_ascii_case(&old_stem) {
                    // Keep the reader's terse style unless ambiguity forbids.
                    (!stem_ambushed)
                        .then(|| new_stem.clone())
                        .or(Some(new_path.clone()))
                } else {
                    Some(new_path.clone())
                }
            };
            let source_note_path = note.path.clone();
            let mut resolve_markdown = |written: &str| -> Option<String> {
                // Same source-relative rules as the index — never a global
                // name lookup that would rewrite a sibling path into a
                // different note's spelling.
                if self.lookup_from(&source_note_path, written) != Some(source_id) {
                    return None;
                }
                Some(new_path.clone())
            };

            let (text, links) = {
                // One parse per candidate note: a rename is a user-visible
                // action measured in clicks, not per keystroke, and the
                // protection must describe this exact text.
                let protected = ProtectedRanges::for_document(&note.text);
                rewrite_links_in(
                    &note.text,
                    &protected,
                    &mut resolve_wiki,
                    &mut resolve_markdown,
                )
            };
            if links > 0 {
                if text.len() > DEFAULT_MAX_NOTE_BYTES {
                    return None;
                }
                // `Vault::build` accepts caller-provided notes, so the
                // mutation boundary must not assume every indexed path came
                // from the hardened scanner. Preflight every file we might
                // rewrite before moving the source.
                let relative = validated_relative_path(&note.path)?;
                let path = existing_regular_file(&root, relative)?;
                edits.push((note.path.clone(), path, text, links as u32));
            }
        }

        // Stage every rewrite before the source moves. Permission, capacity,
        // and stale-temp failures therefore leave the rename wholly refused;
        // only a final atomic replacement can produce a truthful partial.
        let mut staged = Vec::with_capacity(edits.len());
        for (note_path, path, text, links) in edits {
            let temporary = match stage_atomic_write(&path, &text) {
                Ok(temporary) => temporary,
                Err(error) => {
                    eprintln!(
                        "markdev: could not stage rewrite for {}: {error}",
                        path.display()
                    );
                    cleanup_staged_rewrites(&staged);
                    return None;
                }
            };
            staged.push(StagedRewrite {
                note_path,
                path,
                temporary,
                text,
                links,
            });
        }

        if let Some(parent) = to_disk.parent() {
            if let Err(error) = create_contained_directories(&root, parent) {
                eprintln!("markdev: could not create {}: {error}", parent.display());
                cleanup_staged_rewrites(&staged);
                return None;
            }
        }
        if let Err(error) = move_file(&from_disk, &to_disk, destination_is_source) {
            eprintln!("markdev: could not move {from} -> {to}: {error}");
            cleanup_staged_rewrites(&staged);
            return None;
        }

        let mut outcome = RenameOutcome {
            rewritten_notes: 0,
            rewritten_links: 0,
            failed_rewrites: 0,
            complete: true,
        };
        let mut batch_updates: Vec<(String, String)> = Vec::with_capacity(staged.len() + 1);
        for rewrite in staged {
            // Atomic replace, matching what the app's own saves do: a crash
            // mid-write must leave the old note, never a truncated one.
            if let Err(error) = commit(&rewrite.temporary, &rewrite.path) {
                eprintln!(
                    "markdev: could not rewrite {}: {error}",
                    rewrite.path.display()
                );
                let _ = std::fs::remove_file(&rewrite.temporary);
                outcome.failed_rewrites = outcome.failed_rewrites.saturating_add(1);
                outcome.complete = false;
                continue;
            }
            batch_updates.push((rewrite.note_path, rewrite.text));
            outcome.rewritten_notes = outcome.rewritten_notes.saturating_add(1);
            outcome.rewritten_links = outcome.rewritten_links.saturating_add(rewrite.links);
        }

        batch_updates.push((to.to_string(), source_text));
        self.apply_batch(batch_updates, vec![from.to_string()]);

        Some(outcome)
    }

    /// Moves the directory at `from` to `to`, rewrites every wiki link and
    /// Markdown link affected by the move, and re-indexes all descendant notes.
    ///
    /// Rejects path traversal, symlinks, self-descendant destinations, and
    /// collisions on case-insensitive filesystems while allowing case-only
    /// renames of the same directory (`Projects` → `projects`).
    pub fn rename_directory(&mut self, from: &str, to: &str) -> Option<RenameOutcome> {
        self.rename_directory_with_commit(from, to, commit_staged_write)
    }

    fn rename_directory_with_commit<F>(
        &mut self,
        from: &str,
        to: &str,
        mut commit: F,
    ) -> Option<RenameOutcome>
    where
        F: FnMut(&Path, &Path) -> io::Result<()>,
    {
        let from_relative = validated_relative_path(from)?;
        let to_relative = validated_relative_path(to)?;
        if from == to || is_descendant_path_ignore_ascii_case(to, from) {
            return None;
        }

        let root = std::fs::canonicalize(self.snapshot.root()).ok()?;
        if !std::fs::symlink_metadata(&root)
            .ok()
            .is_some_and(|metadata| metadata.file_type().is_dir())
        {
            return None;
        }
        let from_disk = existing_directory(&root, from_relative)?;
        let to_disk = root.join(to_relative);

        let from_prefix = format!("{from}/");
        let to_prefix = format!("{to}/");

        let mut moved_ids: HashMap<NoteId, String> = HashMap::new();
        for (path, &id) in self.snapshot.by_path.iter() {
            if let Some(rest) = path.strip_prefix(&from_prefix) {
                moved_ids.insert(id, format!("{to_prefix}{rest}"));
            }
        }

        // Refuse if any non-moved indexed note lives at or under `to`
        // (case-insensitively), or if any moved note's new path collides with
        // an unrelated indexed note.
        if self.snapshot.by_path.iter().any(|(path, &id)| {
            !moved_ids.contains_key(&id)
                && (path.eq_ignore_ascii_case(to)
                    || starts_with_prefix_ignore_ascii_case(path, &to_prefix))
        }) {
            return None;
        }

        // Filesystem collision check: refuse any existing file, symlink, or
        // distinct directory at `to_disk`, while allowing a case-only rename
        // of the same directory onto itself.
        let destination_is_source = match std::fs::symlink_metadata(&to_disk) {
            Ok(metadata) => {
                if metadata.file_type().is_symlink() || !metadata.file_type().is_dir() {
                    return None;
                }
                let same_dir = std::fs::canonicalize(&to_disk)
                    .ok()
                    .is_some_and(|destination| destination == from_disk);
                if !same_dir {
                    return None;
                }
                true
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => false,
            Err(_) => return None,
        };

        // Plan link rewrites against the immutable pre-move index.
        let mut edits: Vec<(NoteId, PathBuf, Option<PathBuf>, String, u32)> = Vec::new();
        for note in self.snapshot.notes() {
            let Some(&index) = self.snapshot.by_path.get(note.path.as_str()) else {
                continue;
            };
            let old_source_path = note.path.as_str();
            let new_source_path = moved_ids
                .get(&index)
                .map(String::as_str)
                .unwrap_or(old_source_path);

            let mut resolve_wiki = |written: &str| -> Option<String> {
                let Some(target_index) = self.lookup(written) else {
                    // Not a note: a wikilink to anything else names its file
                    // by vault path, so one under the folder moves with it.
                    return moved_attachment_wiki_target(&root, written, from, to);
                };
                let new_target_path = moved_ids.get(&target_index)?;
                let old_target_stem = stem(&self.snapshot.note_by_id(target_index)?.path);
                let new_target_no_ext = without_extension(new_target_path);
                if written.eq_ignore_ascii_case(&old_target_stem) {
                    // Bare stems do not name the folder. Keep them untouched
                    // unless another note shares the same stem and the folder
                    // move could change tie-breaking.
                    let stem_shared = self.snapshot.by_path.iter().any(|(other, &other_id)| {
                        other_id != target_index
                            && stem(other).eq_ignore_ascii_case(&old_target_stem)
                    });
                    if stem_shared {
                        Some(new_target_no_ext)
                    } else {
                        None
                    }
                } else {
                    Some(new_target_no_ext)
                }
            };

            let mut resolve_markdown = |written: &str| -> Option<String> {
                let Some(target_index) = self.lookup_from(old_source_path, written) else {
                    return moved_attachment_markdown_target(
                        &root,
                        old_source_path,
                        new_source_path,
                        written,
                        from,
                        to,
                    );
                };
                let source_moved = moved_ids.contains_key(&index);
                let target_moved = moved_ids.contains_key(&target_index);
                if !source_moved && !target_moved {
                    return None;
                }
                let new_target_path = match moved_ids.get(&target_index) {
                    Some(path) => path.as_str(),
                    None => self.snapshot.note_by_id(target_index)?.path.as_str(),
                };
                let expected_key = without_extension(new_target_path).to_lowercase();
                if normalize_markdown_target(new_source_path, written)
                    .is_some_and(|key| key == expected_key)
                {
                    return None;
                }
                if written.starts_with('/') {
                    Some(format!("/{}", without_extension(new_target_path)))
                } else {
                    Some(relative_markdown_target(new_source_path, new_target_path))
                }
            };

            let (text, links) = {
                let protected = ProtectedRanges::for_document(&note.text);
                rewrite_links_in(
                    &note.text,
                    &protected,
                    &mut resolve_wiki,
                    &mut resolve_markdown,
                )
            };
            if links > 0 {
                if text.len() > DEFAULT_MAX_NOTE_BYTES {
                    return None;
                }
                let relative = validated_relative_path(&note.path)?;
                let pre_move_path = existing_regular_file(&root, relative)?;
                let post_move_path = moved_ids
                    .get(&index)
                    .and_then(|new_rel| validated_relative_path(new_rel))
                    .map(|new_rel| root.join(new_rel));
                edits.push((index, pre_move_path, post_move_path, text, links as u32));
            }
        }

        // Stage every rewrite before the directory moves. For notes inside the
        // directory being moved, staging happens under `from_disk`; once
        // `from_disk` moves to `to_disk`, their staged temporary and target
        // paths follow into `to_disk`.
        struct DirectoryStagedRewrite {
            index: NoteId,
            pre_move_temporary: PathBuf,
            post_move_temporary: PathBuf,
            post_move_path: PathBuf,
            text: String,
            links: u32,
        }

        let mut staged: Vec<DirectoryStagedRewrite> = Vec::with_capacity(edits.len());
        for (index, pre_move_path, post_move_path, text, links) in edits {
            let temporary = match stage_atomic_write(&pre_move_path, &text) {
                Ok(temporary) => temporary,
                Err(error) => {
                    eprintln!(
                        "markdev: could not stage rewrite for {}: {error}",
                        pre_move_path.display()
                    );
                    for entry in &staged {
                        let _ = std::fs::remove_file(&entry.pre_move_temporary);
                    }
                    return None;
                }
            };
            let (post_move_temporary, final_path) = if let Some(dest_path) = post_move_path {
                let temp_name = temporary.file_name()?.to_os_string();
                let dest_parent = dest_path.parent()?;
                (dest_parent.join(temp_name), dest_path)
            } else {
                (temporary.clone(), pre_move_path)
            };
            staged.push(DirectoryStagedRewrite {
                index,
                pre_move_temporary: temporary,
                post_move_temporary,
                post_move_path: final_path,
                text,
                links,
            });
        }

        if let Some(parent) = to_disk.parent() {
            if parent != root {
                if let Err(error) = create_contained_directories(&root, parent) {
                    eprintln!("markdev: could not create {}: {error}", parent.display());
                    for entry in &staged {
                        let _ = std::fs::remove_file(&entry.pre_move_temporary);
                    }
                    return None;
                }
            }
        }

        if let Err(error) = move_directory(&from_disk, &to_disk, destination_is_source) {
            eprintln!("markdev: could not move directory {from} -> {to}: {error}");
            for entry in &staged {
                let _ = std::fs::remove_file(&entry.pre_move_temporary);
            }
            return None;
        }

        let mut outcome = RenameOutcome {
            rewritten_notes: 0,
            rewritten_links: 0,
            failed_rewrites: 0,
            complete: true,
        };
        // Index changes go through `apply_batch`, never by writing a note's
        // text or path in place: notes are shared `Arc<Note>`s behind
        // reverse indexes (by name, by link target, backlinks) that only the
        // batch path keeps consistent.
        let mut rewritten_text: HashMap<NoteId, String> = HashMap::new();
        for rewrite in staged {
            if let Err(error) = commit(&rewrite.post_move_temporary, &rewrite.post_move_path) {
                eprintln!(
                    "markdev: could not rewrite {}: {error}",
                    rewrite.post_move_path.display()
                );
                let _ = std::fs::remove_file(&rewrite.post_move_temporary);
                outcome.failed_rewrites = outcome.failed_rewrites.saturating_add(1);
                outcome.complete = false;
                continue;
            }
            rewritten_text.insert(rewrite.index, rewrite.text);
            outcome.rewritten_notes = outcome.rewritten_notes.saturating_add(1);
            outcome.rewritten_links = outcome.rewritten_links.saturating_add(rewrite.links);
        }

        let mut batch_updates: Vec<(String, String)> = Vec::new();
        let mut batch_removals: Vec<String> = Vec::new();
        for (path, &id) in self.snapshot.by_path.iter() {
            let moved_to = moved_ids.get(&id);
            let new_text = rewritten_text.remove(&id);
            if moved_to.is_none() && new_text.is_none() {
                continue;
            }
            let Some(note) = self.snapshot.note_by_id(id) else {
                continue;
            };
            let text = new_text.unwrap_or_else(|| note.text.clone());
            if let Some(new_path) = moved_to {
                batch_removals.push(path.to_string());
                batch_updates.push((new_path.clone(), text));
            } else {
                batch_updates.push((path.to_string(), text));
            }
        }
        self.apply_batch(batch_updates, batch_removals);

        Some(outcome)
    }
}

/// Resolves an existing real directory (not a symlink) and proves it remains
/// strictly beneath `root`.
fn existing_directory(root: &Path, relative: &Path) -> Option<PathBuf> {
    reject_symlinked_components(root, relative, false).ok()?;
    let path = root.join(relative);
    let metadata = std::fs::symlink_metadata(&path).ok()?;
    if metadata.file_type().is_symlink() || !metadata.file_type().is_dir() {
        return None;
    }
    let canonical = std::fs::canonicalize(path).ok()?;
    (canonical.starts_with(root) && canonical != root).then_some(canonical)
}

fn starts_with_prefix_ignore_ascii_case(value: &str, prefix: &str) -> bool {
    value
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

fn is_descendant_path_ignore_ascii_case(candidate: &str, ancestor: &str) -> bool {
    let prefix = format!("{ancestor}/");
    starts_with_prefix_ignore_ascii_case(candidate, &prefix)
}

/// Where a vault path lands when the folder `from` becomes `to`, or `None`
/// when it is not inside `from`. Compared ASCII-case-insensitively, as the
/// rest of the directory rename is, because the volume usually is.
fn moved_vault_path(path: &str, from: &str, to: &str) -> Option<String> {
    if path.eq_ignore_ascii_case(from) {
        return Some(to.to_string());
    }
    let prefix = format!("{from}/");
    if !starts_with_prefix_ignore_ascii_case(path, &prefix) {
        return None;
    }
    Some(format!("{to}/{}", &path[prefix.len()..]))
}

/// Whether `path` names something on disk inside the vault. A link to a file
/// that is not there is left as written rather than guessed at.
fn exists_in_vault(root: &Path, path: &str) -> bool {
    validated_relative_path(path)
        .is_some_and(|relative| std::fs::symlink_metadata(root.join(relative)).is_ok())
}

/// The vault path a Markdown destination written in `source_note` names,
/// spelled as written, and whether it was written from the vault root.
/// `None` for URLs, fragments, and anything that climbs out of the vault.
fn markdown_vault_target(source_note: &str, written: &str) -> Option<(String, bool)> {
    let decoded = percent_decode_once(written);
    let trimmed = decoded.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('#')
        || trimmed.starts_with("//")
        || has_url_scheme(trimmed)
    {
        return None;
    }
    let (folded, rooted) = match trimmed.strip_prefix('/') {
        Some(rest) => (fold_vault_path("", rest)?, true),
        None => (fold_vault_path(parent_dir(source_note), trimmed)?, false),
    };
    (!folded.is_empty()).then_some((folded, rooted))
}

/// The rewrite for a Markdown link that names something other than a note —
/// a picture, a PDF, the folder itself — when the folder `from` becomes `to`.
///
/// Two things can break such a link: its target moving (it is inside the
/// folder), and its source moving (a relative link from a note inside the
/// folder to a file outside it, when the move changes the folder's depth).
fn moved_attachment_markdown_target(
    root: &Path,
    old_source: &str,
    new_source: &str,
    written: &str,
    from: &str,
    to: &str,
) -> Option<String> {
    let (old_target, rooted) = markdown_vault_target(old_source, written)?;
    let moved_target = moved_vault_path(&old_target, from, to);
    if moved_target.is_none() && old_source == new_source {
        return None;
    }
    if !exists_in_vault(root, &old_target) {
        return None;
    }
    let new_target = moved_target.unwrap_or(old_target);
    if markdown_vault_target(new_source, written).is_some_and(|(path, _)| path == new_target) {
        return None;
    }
    let replacement = if rooted {
        format!("/{new_target}")
    } else {
        relative_vault_path(new_source, &new_target)
    };
    // A bare space ends a Markdown destination; keep the link one link.
    if replacement.contains(' ') && !written.contains(' ') {
        Some(replacement.replace(' ', "%20"))
    } else {
        Some(replacement)
    }
}

/// The rewrite for a wikilink that names something other than a note. Its
/// path is from the vault root, so only a target inside the folder moves.
fn moved_attachment_wiki_target(
    root: &Path,
    written: &str,
    from: &str,
    to: &str,
) -> Option<String> {
    let (path, rooted) = match written.strip_prefix('/') {
        Some(rest) => (rest, true),
        None => (written, false),
    };
    let moved = moved_vault_path(path, from, to)?;
    if !exists_in_vault(root, path) {
        return None;
    }
    Some(if rooted { format!("/{moved}") } else { moved })
}

/// Computes a source-relative Markdown path (without `.md`) from `from_note`
/// to `to_note`.
fn relative_markdown_target(from_note: &str, to_note: &str) -> String {
    relative_vault_path(from_note, &without_extension(to_note))
}

/// Computes the path of `to_path` relative to the folder holding `from_note`,
/// keeping `to_path`'s spelling (extension included).
fn relative_vault_path(from_note: &str, to_path: &str) -> String {
    let from_dir: Vec<&str> = from_note
        .rsplit_once('/')
        .map(|(dir, _)| dir.split('/').collect())
        .unwrap_or_default();
    let (to_dir, to_name): (Vec<&str>, &str) = match to_path.rsplit_once('/') {
        Some((dir, name)) => (dir.split('/').collect(), name),
        None => (Vec::new(), to_path),
    };
    let common = from_dir
        .iter()
        .zip(to_dir.iter())
        .take_while(|(a, b)| a == b)
        .count();
    let mut parts: Vec<&str> = Vec::new();
    parts.extend(std::iter::repeat_n("..", from_dir.len() - common));
    parts.extend_from_slice(&to_dir[common..]);
    parts.push(to_name);
    parts.join("/")
}

fn move_directory(from: &Path, to: &Path, destination_is_source: bool) -> io::Result<()> {
    if destination_is_source {
        return std::fs::rename(from, to);
    }
    #[cfg(target_os = "macos")]
    {
        rename_without_replacing(from, to)
    }
    #[cfg(not(target_os = "macos"))]
    {
        match std::fs::symlink_metadata(to) {
            Ok(_) => Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "destination already exists",
            )),
            Err(error) if error.kind() == io::ErrorKind::NotFound => std::fs::rename(from, to),
            Err(error) => Err(error),
        }
    }
}

/// Resolves an existing regular file and proves it remains beneath `root`.
pub(crate) fn existing_regular_file(root: &Path, relative: &Path) -> Option<PathBuf> {
    let path = root.join(relative);
    let metadata = std::fs::symlink_metadata(&path).ok()?;
    if metadata.file_type().is_symlink() || !metadata.file_type().is_file() {
        return None;
    }
    let canonical = std::fs::canonicalize(path).ok()?;
    canonical.starts_with(root).then_some(canonical)
}

/// Creates a destination parent without accepting a symlink at any existing
/// component, then proves the resulting directory resolves under `root`.
fn create_contained_directories(root: &Path, parent: &Path) -> io::Result<()> {
    let relative = parent.strip_prefix(root).map_err(|_| {
        io::Error::new(
            io::ErrorKind::PermissionDenied,
            "destination left the vault",
        )
    })?;
    reject_symlinked_components(root, relative, true)?;
    std::fs::create_dir_all(parent)?;
    reject_symlinked_components(root, relative, false)?;

    let canonical = std::fs::canonicalize(parent)?;
    if !canonical.starts_with(root) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "destination parent resolved outside the vault",
        ));
    }
    Ok(())
}

fn reject_symlinked_components(
    root: &Path,
    relative: &Path,
    allow_missing_tail: bool,
) -> io::Result<()> {
    let mut current = root.to_path_buf();
    let mut missing = false;
    for component in relative.components() {
        let Component::Normal(component) = component else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "destination contained a non-normal component",
            ));
        };
        current.push(component);
        if missing {
            continue;
        }
        match std::fs::symlink_metadata(&current) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "destination parent contains a symlink",
                ));
            }
            Ok(metadata) if !metadata.file_type().is_dir() => {
                return Err(io::Error::new(
                    io::ErrorKind::NotADirectory,
                    "destination parent contains a non-directory",
                ));
            }
            Ok(_) => {}
            Err(error) if allow_missing_tail && error.kind() == io::ErrorKind::NotFound => {
                missing = true;
            }
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

/// `a/b/name.md` becomes `a/b/name`; non-markdown extensions are kept.
fn without_extension(path: &str) -> String {
    strip_markdown_extension(path).to_string()
}

static TEMPORARY_SEQUENCE: AtomicU64 = AtomicU64::new(0);
const TEMPORARY_ATTEMPTS: usize = 32;

/// Writes bounded replacement bytes to a uniquely named sibling and flushes
/// them. A fixed name made one stale crash artifact a permanent denial of
/// service; process plus monotonic sequence avoids that without deleting an
/// unknown file another process may still own.
pub(crate) fn stage_atomic_write(path: &Path, text: &str) -> io::Result<PathBuf> {
    if text.len() > DEFAULT_MAX_NOTE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "rewritten note exceeds the note byte limit",
        ));
    }
    let permissions = std::fs::symlink_metadata(path)?.permissions();
    let parent = path.parent().ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidInput, "note has no parent directory")
    })?;

    for _ in 0..TEMPORARY_ATTEMPTS {
        let sequence = TEMPORARY_SEQUENCE.fetch_add(1, Ordering::Relaxed);
        let temporary = parent.join(format!(".markdev-tmp-{}-{sequence}", std::process::id()));
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        deny_symlink_traversal(&mut options);
        let mut file = match options.open(&temporary) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        };
        let staged = (|| {
            file.set_permissions(permissions.clone())?;
            file.write_all(text.as_bytes())?;
            file.sync_all()
        })();
        drop(file);
        if let Err(error) = staged {
            let _ = std::fs::remove_file(&temporary);
            return Err(error);
        }
        return Ok(temporary);
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "could not reserve a unique rewrite temporary",
    ))
}

pub(crate) fn commit_staged_write(temporary: &Path, path: &Path) -> io::Result<()> {
    std::fs::rename(temporary, path)
}

fn cleanup_staged_rewrites(staged: &[StagedRewrite]) {
    for rewrite in staged {
        let _ = std::fs::remove_file(&rewrite.temporary);
    }
}

/// Moves a file, falling back to copy-then-remove when `rename(2)` refuses —
/// vaults live on whatever volume the reader chose, and those do not always
/// agree about cross-device renames.
fn move_file(from: &Path, to: &Path, destination_is_source: bool) -> std::io::Result<()> {
    if destination_is_source {
        move_file_with(from, to, DEFAULT_MAX_NOTE_BYTES, |source, destination| {
            std::fs::rename(source, destination)
        })
    } else {
        move_file_with(from, to, DEFAULT_MAX_NOTE_BYTES, rename_without_replacing)
    }
}

/// Atomically refuses a destination created after collision preflight.
#[cfg(target_os = "macos")]
fn rename_without_replacing(from: &Path, to: &Path) -> io::Result<()> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;

    const AT_FDCWD: i32 = -2;
    const RENAME_EXCL: u32 = 0x0000_0004;
    unsafe extern "C" {
        fn renameatx_np(
            from_fd: i32,
            from: *const std::ffi::c_char,
            to_fd: i32,
            to: *const std::ffi::c_char,
            flags: u32,
        ) -> i32;
    }

    let from = CString::new(from.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "source contains NUL"))?;
    let to = CString::new(to.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "destination contains NUL"))?;
    let result =
        unsafe { renameatx_np(AT_FDCWD, from.as_ptr(), AT_FDCWD, to.as_ptr(), RENAME_EXCL) };
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(not(target_os = "macos"))]
fn rename_without_replacing(from: &Path, to: &Path) -> io::Result<()> {
    // `std::fs::rename` may overwrite a destination created after preflight.
    // Linking is exclusive on every supported filesystem; unlinking the old
    // name completes the move while retaining the source on every failure.
    std::fs::hard_link(from, to)?;
    if let Err(error) = std::fs::remove_file(from) {
        let _ = std::fs::remove_file(to);
        return Err(error);
    }
    Ok(())
}

fn move_file_with<F>(from: &Path, to: &Path, maximum_bytes: usize, rename: F) -> io::Result<()>
where
    F: FnOnce(&Path, &Path) -> io::Result<()>,
{
    match rename(from, to) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::CrossesDevices => {
            copy_then_remove(from, to, maximum_bytes)
        }
        Err(error) => Err(error),
    }
}

fn copy_then_remove(from: &Path, to: &Path, maximum_bytes: usize) -> io::Result<()> {
    let mut source_options = std::fs::OpenOptions::new();
    source_options.read(true);
    harden_read_open(&mut source_options);
    let mut source = source_options.open(from)?;
    let source_metadata = source.metadata()?;
    if !source_metadata.file_type().is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "rename source is no longer a regular file",
        ));
    }
    if source_metadata.len() > u64::try_from(maximum_bytes).unwrap_or(u64::MAX) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "rename source exceeds the copy byte limit",
        ));
    }
    let permissions = source_metadata.permissions();
    let mut destination_options = std::fs::OpenOptions::new();
    destination_options.write(true).create_new(true);
    deny_symlink_traversal(&mut destination_options);
    let mut destination = destination_options.open(to)?;

    let copy_result = (|| {
        let maximum_bytes = u64::try_from(maximum_bytes).unwrap_or(u64::MAX);
        let copied = io::copy(
            &mut Read::by_ref(&mut source).take(maximum_bytes.saturating_add(1)),
            &mut destination,
        )?;
        if copied > maximum_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "rename source grew beyond the copy byte limit",
            ));
        }
        destination.set_permissions(permissions)?;
        destination.sync_all()
    })();
    drop(destination);
    if let Err(error) = copy_result {
        let _ = std::fs::remove_file(to);
        return Err(error);
    }

    if let Err(error) = std::fs::remove_file(from) {
        // A failed fallback must leave the source as the sole authoritative
        // copy. Cleanup is best-effort, but the source is never touched again.
        let _ = std::fs::remove_file(to);
        return Err(error);
    }
    Ok(())
}

fn deny_symlink_traversal(options: &mut std::fs::OpenOptions) {
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        const O_NOFOLLOW_ANY: i32 = 0x2000_0000;
        options.custom_flags(O_NOFOLLOW_ANY);
    }
    #[cfg(not(target_os = "macos"))]
    let _ = options;
}

fn harden_read_open(options: &mut std::fs::OpenOptions) {
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        const O_NOFOLLOW_ANY: i32 = 0x2000_0000;
        const O_NONBLOCK: i32 = 0x0004;
        options.custom_flags(O_NOFOLLOW_ANY | O_NONBLOCK);
    }
    #[cfg(not(target_os = "macos"))]
    let _ = options;
}

/// Rewrites wikilink and Markdown-link targets in `source`.
///
/// Each closure is asked with the target exactly as written and answers:
/// `None` — leave it alone, or `Some(replacement)` — put this in its place.
/// Splitting "should change" from "change into what" is how the alias, the
/// anchor, and Markdown's `.md` suffix all survive without this function
/// knowing anything about either vault.
pub fn rewrite_links_in(
    source: &str,
    protected: &ProtectedRanges,
    wiki: &mut dyn FnMut(&str) -> Option<String>,
    markdown: &mut dyn FnMut(&str) -> Option<String>,
) -> (String, usize) {
    let mut result = String::with_capacity(source.len());
    let mut rewritten = 0;
    let mut cursor = 0;

    while let Some(offset) = source[cursor..].find("[[") {
        let open = cursor + offset;

        // Code first, before anything about the token is decided: a `[[`
        // inside a fence is sample text, and scanning into it at all risks
        // the scanner's opinion outranking the reader's.
        if protected.covers(open) {
            // Emit up to the marker verbatim and step past it; the next
            // iteration resumes the search *after* this opener, so a fence
            // full of brackets costs one skip each rather than a rescan.
            result.push_str(&source[cursor..open + 2]);
            cursor = open + 2;
            continue;
        }

        match source[open..].find("]]") {
            Some(close_offset) => {
                let close = open + close_offset + 2;

                // An unclosed inner `[[` makes this outer one prose — but
                // its characters are still somebody's text. Keep them all
                // and resume one byte in, letting the scanner rediscover
                // whatever real token sits inside: `a [[b [[c]] d` must end
                // as `a [[b [[c]] d` with `[c]]` rewritten and every byte
                // of `b ` accounted for.
                if source[open + 2..close - 2].contains("[[") {
                    result.push_str(&source[cursor..=open]);
                    cursor = open + 1;
                    continue;
                }

                let token = &source[open + 2..close - 2];
                // Target is everything before `|` (alias) or `#` (anchor),
                // both of which survive a rename untouched.
                let cut = token.find(['|', '#']).unwrap_or(token.len());
                let (target, rest) = token.split_at(cut);

                if let Some(replacement) = wiki(target.trim()) {
                    result.push_str(&source[cursor..open + 2]);
                    result.push_str(&replacement);
                    result.push_str(rest);
                    result.push_str("]]");
                    rewritten += 1;
                } else {
                    // Left alone is still emitted: rejection decides *what
                    // happens to the link*, never whether its text exists.
                    result.push_str(&source[cursor..close]);
                }
                cursor = close;
            }
            None => {
                // No closing pair anywhere ahead: everything from here is
                // prose.
                break;
            }
        }
    }
    result.push_str(&source[cursor.min(source.len())..]);

    // The markdown pass scans the *rewritten* text, whose offsets moved
    // wherever a wikilink was replaced with a path of a different length.
    // Protection therefore comes from a fresh parse of exactly what this
    // pass is about to scan — the parse of the original describes a string
    // nobody is holding any more. Replacements are note paths and stems,
    // so they cannot themselves introduce fences or math; the fresh parse
    // sees the same code regions at their new positions.
    let markdown_protected = ProtectedRanges::for_document(&result);
    let (result, markdown_rewritten) =
        rewrite_markdown_targets(&result, &markdown_protected, markdown);
    rewritten += markdown_rewritten;

    (result, rewritten)
}

fn rewrite_markdown_targets(
    source: &str,
    protected: &ProtectedRanges,
    markdown: &mut dyn FnMut(&str) -> Option<String>,
) -> (String, usize) {
    let mut result = String::with_capacity(source.len());
    let mut rewritten = 0;
    let mut cursor = 0;

    while let Some(open_offset) = source[cursor..].find("](") {
        let open = cursor + open_offset + 2;

        // Same rule as the wiki scanner: inside code, `](Note.md)` is
        // sample text. Emit through the paren and move past it.
        if protected.covers(open) {
            result.push_str(&source[cursor..open]);
            cursor = open;
            continue;
        }

        result.push_str(&source[cursor..open]);

        let Some(close_offset) = source[open..].find(')') else {
            break;
        };
        let close = open + close_offset;
        let raw = &source[open..close];
        let trimmed = raw.trim();

        // Anchors ride along, exactly as they do in wikilinks.
        let cut = trimmed.find('#').unwrap_or(trimmed.len());
        let (target, anchor) = trimmed.split_at(cut);
        let target = target.trim();
        // Ask with the written spelling (extension included). The callback
        // owns source-relative lookup; this pass only preserves the suffix
        // the reader wrote.
        let written_extension = trailing_markdown_extension(target);

        if let Some(mut replacement) = markdown(target) {
            // Replacements come back without an extension (vault path stems).
            // Put back whatever suffix the link used, so `.mdx` stays `.mdx`.
            if let Some(extension) = written_extension {
                if !has_markdown_extension(&replacement) {
                    replacement.push('.');
                    replacement.push_str(extension);
                }
            }
            result.push_str(&replacement);
            result.push_str(anchor);
            result.push(')');
            rewritten += 1;
        } else {
            result.push_str(raw);
            result.push(')');
        }
        cursor = close + 1;
    }
    result.push_str(&source[cursor.min(source.len())..]);

    (result, rewritten)
}

fn trailing_markdown_extension(path: &str) -> Option<&str> {
    let stripped = strip_markdown_extension(path);
    if stripped.len() == path.len() {
        None
    } else {
        Some(&path[stripped.len() + 1..])
    }
}

#[cfg(test)]
mod move_tests {
    use super::{move_file_with, rewrite_links_in, ProtectedRanges};
    use crate::Vault;
    use markdev_md::MAX_DOCUMENT_BYTES;
    use std::cell::Cell;
    use std::io;

    #[test]
    fn parser_refusal_protects_every_byte_from_link_rewrites() {
        let mut source = String::from("[[Target]] and [target](Target.md) ");
        source.push_str(&"x".repeat(MAX_DOCUMENT_BYTES + 1 - source.len()));
        let protected = ProtectedRanges::for_document(&source);
        let calls = Cell::new(0usize);
        let (rewritten, count) = rewrite_links_in(
            &source,
            &protected,
            &mut |_| {
                calls.set(calls.get() + 1);
                Some("Moved".to_string())
            },
            &mut |_| {
                calls.set(calls.get() + 1);
                Some("Moved".to_string())
            },
        );

        assert_eq!(rewritten, source);
        assert_eq!(count, 0);
        assert_eq!(
            calls.get(),
            0,
            "unclassified source must never reach a rewriter"
        );
    }

    #[test]
    fn non_cross_device_rename_failure_never_copies_or_removes_the_source() {
        let root = std::env::temp_dir().join(format!(
            "markdev-move-refusal-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let root = std::fs::canonicalize(root).unwrap();
        let source = root.join("Source.md");
        let destination = root.join("Destination.md");
        std::fs::write(&source, "irreplaceable").unwrap();

        let result = move_file_with(&source, &destination, 1_024, |_, _| {
            Err(io::Error::new(io::ErrorKind::PermissionDenied, "injected"))
        });

        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
        assert_eq!(std::fs::read_to_string(&source).unwrap(), "irreplaceable");
        assert!(!std::fs::exists(&destination).unwrap());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn cross_device_rename_failure_uses_the_bounded_copy_fallback() {
        let root = std::env::temp_dir().join(format!(
            "markdev-move-cross-device-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let root = std::fs::canonicalize(root).unwrap();
        let source = root.join("Source.md");
        let destination = root.join("Destination.md");
        std::fs::write(&source, "move me").unwrap();

        let result = move_file_with(&source, &destination, 1_024, |_, _| {
            Err(io::Error::from_raw_os_error(18))
        });

        result.unwrap();
        assert!(!std::fs::exists(&source).unwrap());
        assert_eq!(std::fs::read_to_string(&destination).unwrap(), "move me");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn cross_device_copy_refuses_oversized_growth_and_preserves_source() {
        let root = std::env::temp_dir().join(format!(
            "markdev-move-oversized-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let root = std::fs::canonicalize(root).unwrap();
        let source = root.join("Source.md");
        let destination = root.join("Destination.md");
        std::fs::write(&source, vec![b'x'; 1_025]).unwrap();

        let result = move_file_with(&source, &destination, 1_024, |_, _| {
            Err(io::Error::from_raw_os_error(18))
        });

        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::InvalidData);
        assert_eq!(std::fs::metadata(&source).unwrap().len(), 1_025);
        assert!(!std::fs::exists(&destination).unwrap());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn rename_reports_a_typed_partial_after_a_commit_failure() {
        let root = std::env::temp_dir().join(format!(
            "markdev-rename-partial-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(root.join("Source.md"), "# Source").unwrap();
        std::fs::write(root.join("Ref.md"), "See [[Source]].\n").unwrap();
        let mut vault = Vault::open(&root);

        let outcome = vault
            .rename_note_with_commit("Source.md", "Moved.md", |_, _| {
                Err(io::Error::new(io::ErrorKind::PermissionDenied, "injected"))
            })
            .expect("the source move happened");

        assert!(!outcome.complete);
        assert_eq!(outcome.failed_rewrites, 1);
        assert_eq!(outcome.rewritten_notes, 0);
        assert_eq!(outcome.rewritten_links, 0);
        assert!(!std::fs::exists(root.join("Source.md")).unwrap());
        assert!(std::fs::exists(root.join("Moved.md")).unwrap());
        assert_eq!(
            std::fs::read_to_string(root.join("Ref.md")).unwrap(),
            "See [[Source]].\n"
        );
        assert!(vault.note("Source.md").is_none());
        assert!(vault.note("Moved.md").is_some());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn directory_rename_reports_a_typed_partial_after_a_commit_failure() {
        let root = std::env::temp_dir().join(format!(
            "markdev-dir-rename-partial-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("Projects")).unwrap();
        std::fs::write(root.join("Projects/Roadmap.md"), "# Roadmap").unwrap();
        std::fs::write(root.join("Ref.md"), "See [[Projects/Roadmap]].\n").unwrap();
        let mut vault = Vault::open(&root);

        let outcome = vault
            .rename_directory_with_commit("Projects", "Active", |_, _| {
                Err(io::Error::new(io::ErrorKind::PermissionDenied, "injected"))
            })
            .expect("the directory move happened");

        assert!(!outcome.complete);
        assert_eq!(outcome.failed_rewrites, 1);
        assert_eq!(outcome.rewritten_notes, 0);
        assert_eq!(outcome.rewritten_links, 0);
        assert!(!std::fs::exists(root.join("Projects")).unwrap());
        assert!(std::fs::exists(root.join("Active/Roadmap.md")).unwrap());
        assert!(vault.note("Projects/Roadmap.md").is_none());
        assert!(vault.note("Active/Roadmap.md").is_some());
        let _ = std::fs::remove_dir_all(&root);
    }
}
