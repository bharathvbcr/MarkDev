//! Renaming notes with the links that point at them.

use markdev::vault::Vault;

/// Unique-per-call counter: the suite runs its tests in parallel threads,
/// and two of them sharing one directory would delete each other's vault.
static DIRECTORY: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Builds a vault backed by a real directory: the rename moves files.
fn vault(notes: &[(&str, &str)]) -> Vault {
    let serial = DIRECTORY.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    let root = std::env::temp_dir().join(format!("markdev-rename-{}-{serial}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    for (path, text) in notes {
        let file = root.join(path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, text).unwrap();
    }
    Vault::open(&root)
}

#[test]
fn renaming_rewrites_wikilinks_that_resolved_to_the_note() {
    let mut vault = vault(&[
        ("Projects/Roadmap.md", "# Roadmap"),
        (
            "Welcome.md",
            "See [[Roadmap]] and [[roadmap]] and [[Projects/Roadmap]].\n",
        ),
        ("Other.md", "[[Roadmap|the plan]] plus [[Roadmap#Scope]].\n"),
    ]);

    let outcome = vault
        .rename_note("Projects/Roadmap.md", "Plans/Map.md")
        .unwrap();

    let welcome = vault.note("Welcome.md").unwrap().text.clone();
    // Bare stems keep their style — `[[Roadmap]]` becomes `[[Map]]`, whose
    // stem is exactly where the note now lives. Path spellings become paths.
    assert_eq!(
        welcome, "See [[Map]] and [[Map]] and [[Plans/Map]].\n",
        "every spelling that resolved here follows it"
    );
    assert!(vault
        .note("Other.md")
        .unwrap()
        .text
        .contains("[[Map|the plan]]"));
    assert!(vault
        .note("Other.md")
        .unwrap()
        .text
        .contains("[[Map#Scope]]"));
    assert_eq!(outcome.rewritten_notes, 2);

    // The moved note's own text is untouched by its own rename.
    assert_eq!(vault.note("Plans/Map.md").unwrap().text, "# Roadmap");
    assert!(vault.note("Projects/Roadmap.md").is_none());
    assert!(outcome.rewritten_notes == 2, "{outcome:?}");
}

#[test]
fn renaming_moves_the_file_and_creates_its_folder() {
    let mut vault = vault(&[("A.md", "# A\n[[B]]\n"), ("B.md", "# B\n")]);
    vault.rename_note("B.md", "Archive/2026/B-old.md").unwrap();

    assert!(!std::fs::exists(vault.root().join("B.md")).unwrap());
    assert!(std::fs::exists(vault.root().join("Archive/2026/B-old.md")).unwrap());
    // `[[B]]` keeps its bare-stem style: the destination's stem is "B-old",
    // which resolves uniquely, so the terse spelling survives the move.
    assert!(vault.note("A.md").unwrap().text.contains("[[B-old]]"));
}

#[test]
fn bare_links_become_full_paths_when_the_new_stem_would_be_ambiguous() {
    // "Plan" is free before the move — `[[Roadmap]]` resolves to Work alone.
    let mut vault = vault(&[
        ("Other/Plan.md", "# existing Plan"),
        ("Work/Roadmap.md", "# Roadmap"),
        ("Diary.md", "See [[Roadmap]] today.\n"),
    ]);

    vault
        .rename_note("Work/Roadmap.md", "Deep/Plan.md")
        .unwrap();

    // Rewriting to the new stem would spell `[[Plan]]` — which now answers
    // to Other/Plan first. A silent re-pointing is exactly what a rename
    // must not do, so the link is written out in full instead.
    let diary = vault.note("Diary.md").unwrap().text.clone();
    assert_eq!(diary, "See [[Deep/Plan]] today.\n");
}

#[test]
fn links_to_a_like_named_note_elsewhere_are_left_alone() {
    let mut vault = vault(&[
        ("Notes/Roadmap.md", "# Roadmap one"),
        ("Work/Roadmap.md", "# Roadmap two"),
        ("Diary.md", "The shallowest [[Roadmap]] is Notes.\n"),
    ]);

    vault
        .rename_note("Work/Roadmap.md", "Work/Plan.md")
        .unwrap();

    let diary = vault.note("Diary.md").unwrap().text.clone();
    assert!(
        diary.contains("[[Roadmap]]"),
        "a link resolving to the *other* Roadmap must not move: {diary}"
    );
}

#[test]
fn markdown_style_links_are_rewritten_with_their_anchor() {
    let mut vault = vault(&[
        ("Guide.md", "# Guide"),
        (
            "Index.md",
            "Read [the guide](Guide.md) or [deep](guide.md#setup).\n",
        ),
    ]);

    vault.rename_note("Guide.md", "Docs/Guide.md").unwrap();

    let index = vault.note("Index.md").unwrap().text.clone();
    assert!(index.contains("(Docs/Guide.md)"), "{index}");
    assert!(
        index.contains("(Docs/Guide.md#setup)"),
        "anchors ride along: {index}"
    );
    assert!(!index.contains("(Guide.md)"), "{index}");
}

#[test]
fn renaming_to_an_existing_path_is_refused() {
    let mut vault = vault(&[("A.md", "# A"), ("B.md", "# B")]);
    assert!(vault.rename_note("A.md", "B.md").is_none());
    // Nothing moved on disk either.
    assert!(std::fs::exists(vault.root().join("A.md")).unwrap());
}

/// On a case-insensitive filesystem the destination check must ask the disk,
/// not just the index: `Work/a.md` exists even when only `work/A.md` was
/// indexed, and renaming over it would destroy a note the index still
/// believes it holds. This test is meaningful on both filesystem flavours —
/// on a case-sensitive volume it passes trivially, and on APFS (this
/// machine) it is the guard that keeps a silent overwrite from happening.
#[test]
fn renaming_onto_a_case_variant_of_an_existing_file_is_refused() {
    let mut vault = vault(&[
        ("Work/plan.md", "# real work"),
        ("Notes/Plan.md", "# mover"),
    ]);
    assert!(vault.rename_note("Notes/Plan.md", "Work/Plan.md").is_none());

    // The untouched file kept its bytes; the mover stayed put.
    assert_eq!(
        std::fs::read_to_string(vault.root().join("Work/plan.md")).unwrap(),
        "# real work"
    );
    assert!(std::fs::exists(vault.root().join("Notes/Plan.md")).unwrap());
}

/// A case-only rename of a file onto itself is legitimate — same directory
/// entry, nothing to lose — and must not be caught by the collision guard.
#[test]
fn a_case_only_rename_of_the_same_file_is_allowed() {
    let mut vault = vault(&[("Roadmap.md", "# Roadmap")]);
    let outcome = vault.rename_note("Roadmap.md", "roadmap.md");
    // On case-insensitive volumes this succeeds as a spelling change; on
    // case-sensitive ones the destination simply does not exist and it
    // succeeds as an ordinary rename. Either way: not refused.
    assert!(outcome.is_some(), "case-only self-rename was refused");
}

#[test]
fn renaming_an_unknown_path_is_refused() {
    let mut vault = vault(&[("A.md", "# A")]);
    assert!(vault.rename_note("Missing.md", "X.md").is_none());
}

// MARK: - Code is never rewritten

/// A fenced code block holds literal content the reader marked as code —
/// sample commands, embedded Markdown, documentation. A rename that edits
/// inside it corrupts bytes the reader never offered up as links. Obsidian
/// skips these too.
#[test]
fn links_inside_a_fenced_code_block_are_left_alone() {
    let mut vault = vault(&[
        ("Guide.md", "# Guide"),
        (
            "Doc.md",
            concat!(
                "Live [[Guide]] and [live](Guide.md).\n",
                "\n",
                "```md\n",
                "Frozen [sample](Guide.md) and [[Guide]] here\n",
                "```\n",
            ),
        ),
    ]);

    vault.rename_note("Guide.md", "Docs/Guide.md").unwrap();

    let doc = vault.note("Doc.md").unwrap().text.clone();
    assert!(
        doc.contains("(Docs/Guide.md)"),
        "the live links follow the move: {doc}"
    );
    assert!(
        !doc.contains("```md\nFrozen [sample](Docs/Guide.md)"),
        "the fenced sample was rewritten: {doc}"
    );
    assert!(
        doc.contains("Frozen [sample](Guide.md) and [[Guide]] here"),
        "the fenced block must be byte-identical: {doc}"
    );
}

#[test]
fn link_targets_inside_inline_code_are_left_alone() {
    let mut vault = vault(&[
        ("Guide.md", "# Guide"),
        (
            "Doc.md",
            "Run `[x](Guide.md)` verbatim, but read [the real one](Guide.md).\n",
        ),
    ]);

    vault.rename_note("Guide.md", "Docs/Guide.md").unwrap();

    let doc = vault.note("Doc.md").unwrap().text.clone();
    assert!(
        doc.contains("`[x](Guide.md)`"),
        "inline code was rewritten: {doc}"
    );
    assert!(doc.contains("[the real one](Docs/Guide.md)"), "{doc}");
}

/// Math, Mermaid, and frontmatter are rendered or machine-read, never
/// clicked; their source must survive a rename untouched. The fixture leads
/// with non-ASCII so the protection ranges have to cross the UTF-16/byte
/// offset boundary correctly to land where they claim.
#[test]
fn math_mermaid_and_frontmatter_sources_survive_a_rename() {
    let mut vault = vault(&[
        ("Note.md", "# Note"),
        (
            "Doc.md",
            concat!(
                "---\n",
                "ref: \"see [x](Note.md)\"\n",
                "---\n",
                "中文 中文 [live](Note.md)\n",
                "$$x = [y](Note.md)$$\n",
                "```mermaid\n",
                "flowchart LR\n",
                "A[[B [link](Note.md)]]\n",
                "```\n",
            ),
        ),
    ]);

    vault.rename_note("Note.md", "Elsewhere/Note.md").unwrap();

    let doc = vault.note("Doc.md").unwrap().text.clone();
    assert!(doc.contains("中文 中文 [live](Elsewhere/Note.md)"), "{doc}");
    assert!(doc.contains("ref: \"see [x](Note.md)\""), "{doc}");
    assert!(doc.contains("$$x = [y](Note.md)$$"), "{doc}");
    assert!(doc.contains("A[[B [link](Note.md)]]"), "{doc}");
}

#[test]
fn unclosed_brackets_are_left_as_prose() {
    let source = "an [[unclosed thing and [[Real]] after";
    let (rewritten, count) = markdev::vault::rename::rewrite_links_in(
        source,
        &markdev::vault::rename::ProtectedRanges::none(),
        &mut |target| (target == "Real").then(|| "Moved".to_string()),
        &mut |_| None,
    );
    assert_eq!(count, 1, "{rewritten}");
    assert!(rewritten.contains("[[Moved]]"), "{rewritten}");
    assert!(rewritten.contains("[[unclosed thing and "), "{rewritten}");

    // A rejected token must not swallow a valid neighbour.
    let source = "[[Nope]] then [[Real]]";
    let (rewritten, count) = markdev::vault::rename::rewrite_links_in(
        source,
        &markdev::vault::rename::ProtectedRanges::none(),
        &mut |target| (target == "Real").then(|| "Moved".to_string()),
        &mut |_| None,
    );
    assert_eq!(count, 1, "{rewritten}");
    assert_eq!(rewritten, "[[Nope]] then [[Moved]]");
}

#[test]
fn markdown_suffix_and_alias_shapes_survive_a_rewrite() {
    let source = "a [x](Real.md) b [y](real) c [d](Real.md#anchor)";
    let (rewritten, count) = markdev::vault::rename::rewrite_links_in(
        source,
        &markdev::vault::rename::ProtectedRanges::none(),
        &mut |_| None,
        // The scanner hands over the written destination, extension included;
        // the vault callback is what strips and resolves.
        &mut |target| {
            let stem = target
                .rsplit_once('.')
                .map(|(head, _)| head)
                .unwrap_or(target);
            stem.eq_ignore_ascii_case("Real")
                .then(|| "New/Spot".to_string())
        },
    );
    assert_eq!(count, 3, "{rewritten}");
    assert!(rewritten.contains("(New/Spot.md)"), "{rewritten}");
    assert!(rewritten.contains("(New/Spot) "), "{rewritten}");
    assert!(rewritten.contains("(New/Spot.md#anchor)"), "{rewritten}");
}

// MARK: - Directory rename

#[test]
fn renaming_a_directory_moves_descendants_and_rewrites_wiki_and_markdown_links() {
    let mut vault = vault(&[
        (
            "Projects/Roadmap.md",
            "# Roadmap\nSee [[Projects/Architecture]] and [Arch](Architecture.md).\n",
        ),
        ("Projects/Architecture.md", "# Architecture\n"),
        (
            "Projects/Sub/Spec.md",
            "# Spec\nBack to [Roadmap](../Roadmap.md).\n",
        ),
        (
            "Welcome.md",
            concat!(
                "Wiki: [[Projects/Roadmap|plan]], [[Projects/Sub/Spec#goals]], [[Roadmap]].\n",
                "Markdown: [map](Projects/Roadmap.md#q3) and [spec](Projects/Sub/Spec.md).\n",
            ),
        ),
        (
            "Docs/Index.md",
            "Relative: [map](../Projects/Roadmap.md).\n",
        ),
        ("Projects-Archive/Keep.md", "# Keep\n"),
    ]);

    let outcome = vault.rename_directory("Projects", "Active").unwrap();
    assert!(outcome.complete);
    assert_eq!(outcome.failed_rewrites, 0);
    assert!(outcome.rewritten_notes >= 3);
    assert!(outcome.rewritten_links >= 5);

    assert!(!std::fs::exists(vault.root().join("Projects")).unwrap());
    assert!(std::fs::exists(vault.root().join("Active/Roadmap.md")).unwrap());
    assert!(std::fs::exists(vault.root().join("Active/Sub/Spec.md")).unwrap());
    // Sibling folder with shared prefix is untouched.
    assert!(std::fs::exists(vault.root().join("Projects-Archive/Keep.md")).unwrap());
    assert!(vault.note("Projects-Archive/Keep.md").is_some());

    let welcome = vault.note("Welcome.md").unwrap().text.clone();
    assert!(welcome.contains("[[Active/Roadmap|plan]]"), "{welcome}");
    assert!(welcome.contains("[[Active/Sub/Spec#goals]]"), "{welcome}");
    // Bare unique stem stays concise.
    assert!(welcome.contains("[[Roadmap]]"), "{welcome}");
    assert!(welcome.contains("[map](Active/Roadmap.md#q3)"), "{welcome}");
    assert!(welcome.contains("[spec](Active/Sub/Spec.md)"), "{welcome}");

    let docs_index = vault.note("Docs/Index.md").unwrap().text.clone();
    assert!(
        docs_index.contains("[map](../Active/Roadmap.md)"),
        "{docs_index}"
    );

    let roadmap = vault.note("Active/Roadmap.md").unwrap().text.clone();
    assert!(roadmap.contains("[[Active/Architecture]]"), "{roadmap}");
    // Sibling Markdown link still resolves without needing rewrite.
    assert!(roadmap.contains("[Arch](Architecture.md)"), "{roadmap}");
}

#[test]
fn directory_rename_preserves_protected_code_and_frontmatter_ranges() {
    let mut vault = vault(&[
        ("Projects/Guide.md", "# Guide\n"),
        (
            "Doc.md",
            concat!(
                "---\n",
                "related: \"[[Projects/Guide]]\"\n",
                "---\n",
                "Live [[Projects/Guide]] and [live](Projects/Guide.md).\n",
                "\n",
                "```md\n",
                "Frozen [[Projects/Guide]] and [sample](Projects/Guide.md)\n",
                "```\n",
                "\n",
                "Inline `[[Projects/Guide]]` stays literal.\n",
            ),
        ),
    ]);

    let outcome = vault.rename_directory("Projects", "Guides").unwrap();
    assert!(outcome.complete);
    let doc = vault.note("Doc.md").unwrap().text.clone();
    assert!(doc.contains("related: \"[[Projects/Guide]]\""), "{doc}");
    assert!(
        doc.contains("Live [[Guides/Guide]] and [live](Guides/Guide.md)."),
        "{doc}"
    );
    assert!(
        doc.contains("Frozen [[Projects/Guide]] and [sample](Projects/Guide.md)"),
        "{doc}"
    );
    assert!(doc.contains("Inline `[[Projects/Guide]]`"), "{doc}");
}

#[test]
fn directory_rename_handles_empty_folders() {
    let mut vault = vault(&[("Welcome.md", "# Welcome\n")]);
    std::fs::create_dir_all(vault.root().join("Empty")).unwrap();

    let outcome = vault.rename_directory("Empty", "RenamedEmpty").unwrap();
    assert!(outcome.complete);
    assert_eq!(outcome.rewritten_notes, 0);
    assert_eq!(outcome.rewritten_links, 0);
    assert!(!std::fs::exists(vault.root().join("Empty")).unwrap());
    assert!(std::fs::exists(vault.root().join("RenamedEmpty")).unwrap());
}

#[test]
fn directory_rename_rejects_collisions_and_self_descendants_and_traversal() {
    let mut vault = vault(&[
        ("Projects/Roadmap.md", "# Roadmap\n"),
        ("archive/Old.md", "# Old\n"),
    ]);

    // Case-insensitive collision with existing `archive/`
    assert!(vault.rename_directory("Projects", "Archive").is_none());
    // Moving into itself
    assert!(vault.rename_directory("Projects", "Projects/Sub").is_none());
    assert!(vault.rename_directory("Projects", "projects/Sub").is_none());
    // Same path
    assert!(vault.rename_directory("Projects", "Projects").is_none());
    // Path traversal
    assert!(vault.rename_directory("Projects", "../Outside").is_none());
    assert!(vault.rename_directory("../Projects", "Active").is_none());
    // Regular file cannot be renamed with rename_directory
    assert!(vault
        .rename_directory("Projects/Roadmap.md", "Active")
        .is_none());

    assert!(std::fs::exists(vault.root().join("Projects/Roadmap.md")).unwrap());
    assert!(std::fs::exists(vault.root().join("archive/Old.md")).unwrap());
}

#[test]
fn directory_rename_allows_case_only_self_rename() {
    let mut vault = vault(&[
        ("Projects/Roadmap.md", "# Roadmap\n"),
        ("Welcome.md", "See [[Projects/Roadmap]].\n"),
    ]);

    let outcome = vault.rename_directory("Projects", "projects");
    assert!(outcome.is_some(), "case-only self-rename must succeed");
    assert!(vault.note("projects/Roadmap.md").is_some());
    assert!(vault.note("Projects/Roadmap.md").is_none());
}

#[cfg(unix)]
#[test]
fn directory_rename_rejects_symlinked_directory() {
    use std::os::unix::fs::symlink;

    let outside = std::env::temp_dir().join(format!(
        "markdev-outside-dir-{}",
        DIRECTORY.fetch_add(1, std::sync::atomic::Ordering::SeqCst)
    ));
    let _ = std::fs::remove_dir_all(&outside);
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::write(outside.join("Secret.md"), "# Secret").unwrap();

    let mut vault = vault(&[("Welcome.md", "# Welcome\n")]);
    symlink(&outside, vault.root().join("Escape")).unwrap();

    assert!(vault.rename_directory("Escape", "Captured").is_none());
    assert!(std::fs::exists(outside.join("Secret.md")).unwrap());
    let _ = std::fs::remove_dir_all(&outside);
}

#[cfg(feature = "ffi")]
#[test]
fn ffi_md_vault_rename_directory_rewrites_links_and_returns_json_outcome() {
    use std::ffi::{CStr, CString};

    let vault_model = vault(&[
        ("Projects/Roadmap.md", "# Roadmap\n"),
        ("Welcome.md", "See [[Projects/Roadmap]].\n"),
    ]);
    let root_c = CString::new(vault_model.root().to_str().unwrap()).unwrap();
    let from_c = CString::new("Projects").unwrap();
    let to_c = CString::new("Initiatives").unwrap();

    unsafe {
        let handle = markdev::ffi::md_vault_open(root_c.as_ptr());
        assert!(!handle.is_null());

        let result_ptr =
            markdev::ffi::md_vault_rename_directory(handle, from_c.as_ptr(), to_c.as_ptr());
        assert!(!result_ptr.is_null());
        let json = CStr::from_ptr(result_ptr).to_str().unwrap();
        assert!(json.contains("\"complete\":true"), "{json}");
        assert!(json.contains("\"rewritten_notes\":1"), "{json}");
        assert!(json.contains("\"rewritten_links\":1"), "{json}");

        let welcome = std::fs::read_to_string(vault_model.root().join("Welcome.md")).unwrap();
        assert_eq!(welcome, "See [[Initiatives/Roadmap]].\n");

        markdev::ffi::md_vault_free(handle);
    }
}

/// A folder holds more than notes. Its pictures and attachments are named by
/// links too, and a rename that leaves those pointing at the old folder
/// breaks every one of them while reporting itself complete.
#[test]
fn directory_rename_rewrites_links_to_attachments_under_the_folder() {
    let mut vault = vault(&[
        (
            "Projects/Plan.md",
            concat!(
                "# Plan\n",
                "Local ![](diagram.png) and shared ![logo](../assets/logo.png).\n",
            ),
        ),
        (
            "Ref.md",
            concat!(
                "Embed ![](Projects/diagram.png) and ![[Projects/diagram.png]].\n",
                "Rooted ![](/Projects/diagram.png#frag) and [spec](Projects/spec%20v2.pdf).\n",
                "Lookalike ![](Projects-Archive/old.png) and remote ![](https://x.test/Projects/a.png).\n",
                "\n",
                "```md\n",
                "![](Projects/diagram.png)\n",
                "```\n",
            ),
        ),
        ("Projects-Archive/Keep.md", "# Keep\n"),
    ]);
    let root = vault.root().to_path_buf();
    std::fs::write(root.join("Projects/diagram.png"), b"png").unwrap();
    std::fs::write(root.join("Projects/spec v2.pdf"), b"pdf").unwrap();
    std::fs::write(root.join("Projects-Archive/old.png"), b"png").unwrap();
    std::fs::create_dir_all(root.join("assets")).unwrap();
    std::fs::write(root.join("assets/logo.png"), b"png").unwrap();

    let outcome = vault.rename_directory("Projects", "Archive/Done").unwrap();
    assert!(outcome.complete);
    assert_eq!(outcome.failed_rewrites, 0);

    let reference = std::fs::read_to_string(root.join("Ref.md")).unwrap();
    assert_eq!(vault.note("Ref.md").unwrap().text, reference);
    assert!(
        reference
            .contains("Embed ![](Archive/Done/diagram.png) and ![[Archive/Done/diagram.png]]."),
        "{reference}"
    );
    assert!(
        reference.contains("Rooted ![](/Archive/Done/diagram.png#frag)"),
        "{reference}"
    );
    assert!(
        reference.contains("[spec](Archive/Done/spec%20v2.pdf)"),
        "{reference}"
    );
    assert!(
        reference.contains("Lookalike ![](Projects-Archive/old.png) and remote ![](https://x.test/Projects/a.png)."),
        "{reference}"
    );
    assert!(
        reference.contains("```md\n![](Projects/diagram.png)\n```"),
        "{reference}"
    );

    let plan = std::fs::read_to_string(root.join("Archive/Done/Plan.md")).unwrap();
    assert!(plan.contains("Local ![](diagram.png)"), "{plan}");
    assert!(
        plan.contains("shared ![logo](../../assets/logo.png)."),
        "{plan}"
    );
    assert_eq!(outcome.rewritten_links, 5, "{reference}\n{plan}");
    assert_eq!(outcome.rewritten_notes, 2);
}
