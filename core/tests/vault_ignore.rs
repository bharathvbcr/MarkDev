//! Integration tests for unified `.gitignore` / `.git/info/exclude` /
//! `.markdevignore` evaluation, BFS traversal, symlink safety, and scan
//! coverage diagnostics.

use markdev::vault::{IgnoreOptions, Vault, VaultScanLimits};
use std::path::PathBuf;

fn sandbox(label: &str) -> PathBuf {
    std::env::temp_dir().join(format!(
        "markdev-vault-ignore-{label}-{}-{}",
        std::process::id(),
        line!()
    ))
}

#[test]
fn gitignored_vendor_dist_venv_do_not_consume_entry_budget() {
    let root = sandbox("ignored-budget");
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("docs")).unwrap();
    std::fs::write(root.join(".gitignore"), "vendor/\ndist/\nvenv/\n").unwrap();
    std::fs::write(root.join("README.md"), "# Root").unwrap();
    std::fs::write(root.join("docs/Guide.md"), "# Guide").unwrap();

    for ignored in ["vendor", "dist", "venv"] {
        let dir = root.join(ignored);
        std::fs::create_dir_all(&dir).unwrap();
        for i in 0..200 {
            std::fs::write(dir.join(format!("dep-{i:04}.md")), "# Dep").unwrap();
        }
    }

    // Total files in ignored folders (600) far exceeds `max_entries` (50),
    // yet the scan must complete cleanly without counting their descendants.
    let vault = Vault::open_with_options(
        &root,
        VaultScanLimits {
            max_depth: 48,
            max_entries: 50,
            max_note_bytes: 1_048_576,
            max_total_bytes: 8 * 1_048_576,
        },
        IgnoreOptions {
            honor_git_ignore: true,
        },
    );
    let status = vault.scan_status();
    let paths: Vec<_> = vault.notes().iter().map(|n| n.path.as_str()).collect();
    let _ = std::fs::remove_dir_all(&root);

    assert!(status.is_complete(), "expected complete scan: {status:?}");
    assert!(!status.hit_entry_limit);
    assert!(
        status.visited_entries < 10,
        "ignored descendants should not consume visited_entries: {}",
        status.visited_entries
    );
    assert_eq!(paths, ["README.md", "docs/Guide.md"]);
    assert!(status.top_skipped_directories.is_empty());
}

#[test]
fn git_info_exclude_markdevignore_nested_and_negation_rules_apply() {
    let root = sandbox("rule-sources");
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join(".git/info")).unwrap();
    std::fs::create_dir_all(root.join("sub")).unwrap();
    std::fs::create_dir_all(root.join("node_modules/pkg")).unwrap();

    // `.git/info/exclude` ignores `scratch/`
    std::fs::write(root.join(".git/info/exclude"), "scratch/\n").unwrap();
    // Root `.gitignore` ignores `*.generated.md` except `keep.generated.md`
    std::fs::write(
        root.join(".gitignore"),
        "# comment\n*.generated.md\n!keep.generated.md\n",
    )
    .unwrap();
    // Root `.markdevignore` ignores `drafts/`
    std::fs::write(root.join(".markdevignore"), "drafts/\n").unwrap();
    // Nested `sub/.gitignore` ignores `local.md` only under `sub/`
    std::fs::write(root.join("sub/.gitignore"), "local.md\n").unwrap();

    std::fs::create_dir_all(root.join("scratch")).unwrap();
    std::fs::create_dir_all(root.join("drafts")).unwrap();

    std::fs::write(root.join("README.md"), "# Root").unwrap();
    std::fs::write(root.join("local.md"), "# Root local").unwrap();
    std::fs::write(root.join("drop.generated.md"), "# Drop").unwrap();
    std::fs::write(root.join("keep.generated.md"), "# Keep").unwrap();
    std::fs::write(root.join("scratch/temp.md"), "# Scratch").unwrap();
    std::fs::write(root.join("drafts/wip.md"), "# Draft").unwrap();
    std::fs::write(root.join("sub/local.md"), "# Sub local").unwrap();
    std::fs::write(root.join("sub/visible.md"), "# Sub visible").unwrap();
    std::fs::write(root.join("node_modules/pkg/README.md"), "# Dep").unwrap();

    let vault = Vault::open_with_options(
        &root,
        VaultScanLimits::default(),
        IgnoreOptions {
            honor_git_ignore: true,
        },
    );
    let paths: Vec<_> = vault.notes().iter().map(|n| n.path.as_str()).collect();
    let _ = std::fs::remove_dir_all(&root);

    assert_eq!(
        paths,
        [
            "README.md",
            "keep.generated.md",
            "local.md",
            "sub/visible.md"
        ]
    );
}

#[cfg(unix)]
#[test]
fn symlinked_ignore_files_are_never_followed() {
    use std::os::unix::fs::symlink;

    let base = sandbox("symlink-ignore");
    let root = base.join("vault");
    let outside = base.join("outside");
    let _ = std::fs::remove_dir_all(&base);
    std::fs::create_dir_all(&root).unwrap();
    std::fs::create_dir_all(&outside).unwrap();

    // Outside file tries to ignore `Important.md`.
    let outside_ignore = outside.join("evil.gitignore");
    std::fs::write(&outside_ignore, "Important.md\n").unwrap();
    symlink(&outside_ignore, root.join(".gitignore")).unwrap();
    symlink(&outside_ignore, root.join(".markdevignore")).unwrap();
    std::fs::write(root.join("Important.md"), "# Important").unwrap();

    let vault = Vault::open(&root);
    let paths: Vec<_> = vault.notes().iter().map(|n| n.path.as_str()).collect();
    let _ = std::fs::remove_dir_all(&base);

    // Because symlinked ignore files are ignored (fail-closed), Important.md is still indexed.
    assert_eq!(paths, ["Important.md"]);
}

#[test]
fn oversized_gitignore_is_bounded_and_does_not_hang() {
    let root = sandbox("bounded-ignore");
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();

    // Write >512 KiB of rules (>4000 lines).
    let mut big_ignore = String::new();
    big_ignore.push_str("ignored_early/\n");
    for i in 0..5_000 {
        big_ignore.push_str(&format!(
            "very_long_pattern_directory_name_{i:05}_padding_padding_padding_padding/\n"
        ));
    }
    std::fs::write(root.join(".gitignore"), big_ignore).unwrap();
    std::fs::create_dir_all(root.join("ignored_early")).unwrap();
    std::fs::write(root.join("ignored_early/Skip.md"), "# Skip").unwrap();
    std::fs::write(root.join("Keep.md"), "# Keep").unwrap();

    let vault = Vault::open_with_options(
        &root,
        VaultScanLimits::default(),
        IgnoreOptions {
            honor_git_ignore: true,
        },
    );
    let paths: Vec<_> = vault.notes().iter().map(|n| n.path.as_str()).collect();
    let _ = std::fs::remove_dir_all(&root);

    assert_eq!(paths, ["Keep.md"]);
}

#[test]
fn bfs_traversal_indexes_root_and_shallow_docs_before_deep_subdirectories_and_reports_top_dirs() {
    let root = sandbox("bfs-order");
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("aaa_massive/nested")).unwrap();
    std::fs::create_dir_all(root.join("docs")).unwrap();

    std::fs::write(root.join("README.md"), "# Root README").unwrap();
    std::fs::write(root.join("Zebra.md"), "# Root Zebra").unwrap();
    std::fs::write(root.join("docs/Guide.md"), "# Shallow Guide").unwrap();
    for i in 0..100 {
        std::fs::write(
            root.join(format!("aaa_massive/nested/File-{i:03}.md")),
            "# Deep",
        )
        .unwrap();
    }

    // Budget allows root entries + depth-1 directories, then caps inside `aaa_massive/nested`.
    let vault = Vault::open_with_limits(
        &root,
        VaultScanLimits {
            max_depth: 48,
            max_entries: 20,
            max_note_bytes: 1_048_576,
            max_total_bytes: 8 * 1_048_576,
        },
    );
    let status = vault.scan_status();
    let paths: Vec<_> = vault.notes().iter().map(|n| n.path.as_str()).collect();
    let _ = std::fs::remove_dir_all(&root);

    // Root docs and shallow `docs/Guide.md` must be indexed even though
    // `aaa_massive` sorts lexically before `docs` and `README.md`!
    assert!(
        paths.contains(&"README.md"),
        "root README.md should be indexed first in BFS: {paths:?}"
    );
    assert!(
        paths.contains(&"Zebra.md"),
        "root Zebra.md should be indexed first in BFS: {paths:?}"
    );
    assert!(
        paths.contains(&"docs/Guide.md"),
        "shallow docs/Guide.md should be indexed before deep nested files: {paths:?}"
    );
    assert!(status.hit_entry_limit);
    assert!(!status.is_complete());
    assert!(
        !status.top_skipped_directories.is_empty(),
        "top_skipped_directories should report budget-consuming dirs"
    );
    assert_eq!(status.top_skipped_directories[0].path, "aaa_massive");
}

/// Git's ignore files describe what a *repository* tracks, not what a reader
/// wants to see: a vault kept in Git routinely ignores its private journal.
/// They are honoured only when the caller opts in.
#[test]
fn gitignore_and_git_info_exclude_are_opt_in() {
    let root = sandbox("opt-in");
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join(".git/info")).unwrap();
    std::fs::create_dir_all(root.join("journal")).unwrap();
    std::fs::create_dir_all(root.join("private")).unwrap();
    std::fs::create_dir_all(root.join("drafts")).unwrap();
    std::fs::write(root.join(".gitignore"), "journal/\n").unwrap();
    std::fs::write(root.join(".git/info/exclude"), "private/\n").unwrap();
    std::fs::write(root.join(".markdevignore"), "drafts/\n").unwrap();
    std::fs::write(root.join("README.md"), "# Root").unwrap();
    std::fs::write(root.join("journal/2026-12-14.md"), "# Today").unwrap();
    std::fs::write(root.join("private/Secret.md"), "# Secret").unwrap();
    std::fs::write(root.join("drafts/wip.md"), "# Draft").unwrap();

    let default_vault = Vault::open(&root);
    let default_paths: Vec<_> = default_vault
        .notes()
        .iter()
        .map(|n| n.path.clone())
        .collect();
    let opted_in = Vault::open_with_options(
        &root,
        VaultScanLimits::default(),
        IgnoreOptions {
            honor_git_ignore: true,
        },
    );
    let opted_in_paths: Vec<_> = opted_in.notes().iter().map(|n| n.path.clone()).collect();
    let _ = std::fs::remove_dir_all(&root);

    assert_eq!(
        default_paths,
        ["README.md", "journal/2026-12-14.md", "private/Secret.md"],
        "by default only .markdevignore and the built-in folders apply"
    );
    assert_eq!(opted_in_paths, ["README.md"]);
}
