//! Integration tests for composable `SyntaxExtensions` bitflags and
//! `DialectPolicy` (including bounded `.obsidian` vault auto-detection).

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use markdev::html::{render_fragment, DialectPolicy, ExportOptions, FileAccess, SyntaxExtensions};

struct TempDir(PathBuf);

impl TempDir {
    fn new(label: &str) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "markdev-syntax-ext-{label}-{}-{n}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn render_with_extensions(source: &str, extensions: SyntaxExtensions) -> String {
    render_fragment(
        source,
        &ExportOptions {
            dialect_policy: DialectPolicy::Explicit(extensions),
            ..Default::default()
        },
    )
    .expect("render succeeds")
    .html
}

#[test]
fn strict_gfm_preserves_literal_obsidian_prose_and_renders_gfm() {
    let source = "\
Keep %%text%% and ^block-id and ^[text] and #tag and ==hi== and [[Wiki]].

- [ ] open
- [x] done
- [/] custom

![caption|300](img.png)

> [!NOTE]
> Standard GFM alert.

> [!FAQ]- Folded?
> Obsidian callout.
";
    let html = render_with_extensions(source, SyntaxExtensions::strict_gfm());

    assert!(html.contains("%%text%%"), "{html}");
    assert!(html.contains("^block-id"), "{html}");
    assert!(!html.contains("class=\"block-id\""), "{html}");
    assert!(html.contains("^[text]"), "{html}");
    assert!(!html.contains("markdev-inline-1"), "{html}");
    assert!(html.contains("#tag"), "{html}");
    assert!(!html.contains("class=\"tag\""), "{html}");
    assert!(html.contains("==hi=="), "{html}");
    assert!(!html.contains("<mark>"), "{html}");
    assert!(html.contains("[[Wiki]]"), "{html}");
    assert!(!html.contains("Wiki.md"), "{html}");
    // Standard GFM tasks still work, custom tasks stay literal.
    assert_eq!(html.matches("type=\"checkbox\"").count(), 2, "{html}");
    assert!(html.contains("[/] custom"), "{html}");
    assert!(!html.contains("data-task=\"/\""), "{html}");
    // Image alt keeps `|300` literally with no width attribute.
    assert!(html.contains("alt=\"caption|300\""), "{html}");
    assert!(!html.contains("width=\"300\""), "{html}");
    // Standard GFM alert renders as callout, Obsidian callout stays plain blockquote.
    assert!(html.contains("data-callout=\"note\""), "{html}");
    assert!(!html.contains("data-callout=\"question\""), "{html}");
    assert!(!html.contains("<details"), "{html}");
    assert!(html.contains("<blockquote>"), "{html}");
}

#[test]
fn each_individual_flag_toggles_only_its_target_construct() {
    let sample = "\
[[Note]] %%hidden%% line ^blk note^[foot] #topic ==mark== ==**bold**==

- [/] wip

![caption|300](pic.png)

> [!FAQ]- Title
> Body
";

    // WIKILINKS
    let wiki = render_with_extensions(sample, SyntaxExtensions::WIKILINKS);
    assert!(wiki.contains("href=\"Note.md\""), "{wiki}");
    assert!(wiki.contains("%%hidden%%"), "{wiki}");
    assert!(!wiki.contains("<mark>"), "{wiki}");
    assert!(!wiki.contains("class=\"tag\""), "{wiki}");
    assert!(!wiki.contains("class=\"block-id\""), "{wiki}");
    assert!(!wiki.contains("markdev-inline-"), "{wiki}");
    assert!(!wiki.contains("data-task="), "{wiki}");
    assert!(wiki.contains("alt=\"caption|300\""), "{wiki}");
    assert!(!wiki.contains("<details"), "{wiki}");

    // COMMENTS
    let comments = render_with_extensions(sample, SyntaxExtensions::COMMENTS);
    assert!(!comments.contains("%%hidden%%"), "{comments}");
    assert!(comments.contains("[[Note]]"), "{comments}");
    assert!(!comments.contains("<mark>"), "{comments}");

    // BLOCK_IDS
    let block_ids = render_with_extensions(
        "Paragraph ^blk\n\n# Title ^hid",
        SyntaxExtensions::BLOCK_IDS,
    );
    assert!(block_ids.contains("id=\"^blk\""), "{block_ids}");
    assert!(block_ids.contains("id=\"^hid\""), "{block_ids}");
    let frag_with = render_fragment(
        "# Title ^hid",
        &ExportOptions {
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::BLOCK_IDS),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(frag_with.headings[0].text, "Title");
    let frag_without = render_fragment(
        "# Title ^hid",
        &ExportOptions {
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::strict_gfm()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(frag_without.headings[0].text, "Title ^hid");

    // INLINE_FOOTNOTES
    let footnotes = render_with_extensions(sample, SyntaxExtensions::INLINE_FOOTNOTES);
    assert!(footnotes.contains("markdev-inline-1"), "{footnotes}");
    // The rewrite must land as a footnote, not as its own spelling.
    assert!(!footnotes.contains("[^markdev-inline-"), "{footnotes}");
    assert!(footnotes.contains("footnote-reference"), "{footnotes}");
    assert!(!footnotes.contains("^[foot]"), "{footnotes}");
    assert!(footnotes.contains("%%hidden%%"), "{footnotes}");

    // TAGS
    let tags = render_with_extensions(sample, SyntaxExtensions::TAGS);
    assert!(tags.contains("<span class=\"tag\">#topic</span>"), "{tags}");
    assert!(!tags.contains("<mark>"), "{tags}");
    assert!(tags.contains("%%hidden%%"), "{tags}");

    // HIGHLIGHTS
    let highlights = render_with_extensions(sample, SyntaxExtensions::HIGHLIGHTS);
    assert!(highlights.contains("<mark>mark</mark>"), "{highlights}");
    assert!(
        highlights.contains("<mark><strong>bold</strong></mark>"),
        "{highlights}"
    );
    assert!(!highlights.contains("class=\"tag\""), "{highlights}");

    // CUSTOM_TASKS
    let tasks = render_with_extensions(sample, SyntaxExtensions::CUSTOM_TASKS);
    assert!(tasks.contains("data-task=\"/\""), "{tasks}");
    assert!(tasks.contains("%%hidden%%"), "{tasks}");

    // IMAGE_SIZE_SYNTAX
    let img = render_with_extensions(sample, SyntaxExtensions::IMAGE_SIZE_SYNTAX);
    assert!(img.contains("alt=\"caption\""), "{img}");
    assert!(img.contains("width=\"300\""), "{img}");
    assert!(img.contains("%%hidden%%"), "{img}");

    // OBSIDIAN_CALLOUTS
    let callouts = render_with_extensions(sample, SyntaxExtensions::OBSIDIAN_CALLOUTS);
    assert!(
        callouts.contains("<details class=\"callout\" data-callout=\"question\""),
        "{callouts}"
    );
    assert!(callouts.contains("%%hidden%%"), "{callouts}");
}

#[test]
fn safe_visual_composition_enables_highlights_and_tags_without_destructive_rewrites() {
    let ext =
        SyntaxExtensions::strict_gfm() | SyntaxExtensions::HIGHLIGHTS | SyntaxExtensions::TAGS;
    let html = render_with_extensions(
        "Use ==important== and #release while keeping %%raw%%, ^blk, and ^[inline].",
        ext,
    );
    assert!(html.contains("<mark>important</mark>"), "{html}");
    assert!(
        html.contains("<span class=\"tag\">#release</span>"),
        "{html}"
    );
    assert!(html.contains("%%raw%%"), "{html}");
    assert!(html.contains("^blk"), "{html}");
    assert!(html.contains("^[inline]"), "{html}");
}

#[test]
fn combinatorial_subsets_interact_deterministically() {
    let flags = [
        SyntaxExtensions::COMMENTS,
        SyntaxExtensions::HIGHLIGHTS,
        SyntaxExtensions::TAGS,
        SyntaxExtensions::BLOCK_IDS,
        SyntaxExtensions::CUSTOM_TASKS,
    ];
    let source = "\
Visible ==hi== #tag %%secret #hidden ==nope==%% ^blk

- [/] task

`%%code%% ^code #code ==code==`
";

    for mask in 0..(1u16 << flags.len()) {
        let mut ext = SyntaxExtensions::strict_gfm();
        for (bit, flag) in flags.iter().enumerate() {
            if (mask & (1 << bit)) != 0 {
                ext |= *flag;
            }
        }
        let html = render_with_extensions(source, ext);

        // Code span is always verbatim even when COMMENTS is disabled.
        assert!(
            html.contains("<code>%%code%% ^code #code ==code==</code>"),
            "mask={mask}: {html}"
        );

        if ext.contains(SyntaxExtensions::COMMENTS) {
            assert!(!html.contains("secret"), "mask={mask}: {html}");
            assert!(!html.contains("#hidden"), "mask={mask}: {html}");
        } else {
            assert!(html.contains("secret"), "mask={mask}: {html}");
        }

        assert_eq!(
            html.contains("<mark>hi</mark>"),
            ext.contains(SyntaxExtensions::HIGHLIGHTS),
            "mask={mask}: {html}"
        );
        assert_eq!(
            html.contains("<span class=\"tag\">#tag</span>"),
            ext.contains(SyntaxExtensions::TAGS),
            "mask={mask}: {html}"
        );
        assert_eq!(
            html.contains("id=\"^blk\""),
            ext.contains(SyntaxExtensions::BLOCK_IDS),
            "mask={mask}: {html}"
        );
        assert_eq!(
            html.contains("data-task=\"/\""),
            ext.contains(SyntaxExtensions::CUSTOM_TASKS),
            "mask={mask}: {html}"
        );
    }
}

#[test]
fn auto_detect_vault_checks_only_configured_vault_root_without_climbing() {
    let temp = TempDir::new("auto-detect");
    let parent = temp.path();
    let vault = parent.join("vault");
    let plain_inside_obsidian_parent = parent.join("outer_obsidian").join("plain_repo");
    fs::create_dir_all(vault.join(".obsidian")).unwrap();
    fs::create_dir_all(parent.join("outer_obsidian").join(".obsidian")).unwrap();
    fs::create_dir_all(&plain_inside_obsidian_parent).unwrap();

    let probe = "%%comment%% ==hi== #tag [[Link]]";

    // 1. vault_root has `.obsidian` -> obsidian_vault()
    let in_vault = render_fragment(
        probe,
        &ExportOptions {
            asset_base: Some(&vault),
            vault_root: Some(&vault),
            file_access: FileAccess::Vault,
            dialect_policy: DialectPolicy::AutoDetectVault,
            ..Default::default()
        },
    )
    .unwrap()
    .html;
    assert!(!in_vault.contains("%%comment%%"), "{in_vault}");
    assert!(in_vault.contains("<mark>hi</mark>"), "{in_vault}");
    assert!(in_vault.contains("class=\"tag\""), "{in_vault}");
    assert!(in_vault.contains("href=\"Link.md\""), "{in_vault}");

    // 2. vault_root lacks `.obsidian`, even though its parent has `.obsidian` -> strict_gfm()
    let confined_plain = render_fragment(
        probe,
        &ExportOptions {
            asset_base: Some(&plain_inside_obsidian_parent),
            vault_root: Some(&plain_inside_obsidian_parent),
            file_access: FileAccess::Vault,
            dialect_policy: DialectPolicy::AutoDetectVault,
            ..Default::default()
        },
    )
    .unwrap()
    .html;
    assert!(confined_plain.contains("%%comment%%"), "{confined_plain}");
    assert!(confined_plain.contains("==hi=="), "{confined_plain}");
    assert!(
        !confined_plain.contains("class=\"tag\""),
        "{confined_plain}"
    );
    assert!(confined_plain.contains("[[Link]]"), "{confined_plain}");

    // 3. vault_root is None -> strict_gfm() even when asset_base is inside a vault
    let no_root = render_fragment(
        probe,
        &ExportOptions {
            asset_base: Some(&vault),
            vault_root: None,
            file_access: FileAccess::Unrestricted,
            dialect_policy: DialectPolicy::AutoDetectVault,
            ..Default::default()
        },
    )
    .unwrap()
    .html;
    assert!(no_root.contains("%%comment%%"), "{no_root}");
    assert!(no_root.contains("==hi=="), "{no_root}");

    // 4. FileAccess::None -> strict_gfm()
    let no_access = render_fragment(
        probe,
        &ExportOptions {
            asset_base: Some(&vault),
            vault_root: Some(&vault),
            file_access: FileAccess::None,
            dialect_policy: DialectPolicy::AutoDetectVault,
            ..Default::default()
        },
    )
    .unwrap()
    .html;
    assert!(no_access.contains("%%comment%%"), "{no_access}");
}

#[test]
fn math_flag_gates_inline_display_and_delimited_math() {
    use markdev::md::options_for;
    use pulldown_cmark::Options;

    assert!(
        !options_for(SyntaxExtensions::strict_gfm()).contains(Options::ENABLE_MATH),
        "strict_gfm() must omit Options::ENABLE_MATH"
    );
    assert!(
        options_for(SyntaxExtensions::obsidian_vault()).contains(Options::ENABLE_MATH),
        "obsidian_vault() must enable Options::ENABLE_MATH"
    );
    assert!(
        options_for(SyntaxExtensions::MATH).contains(Options::ENABLE_MATH),
        "SyntaxExtensions::MATH must enable Options::ENABLE_MATH"
    );

    let source = "Inline $x + 1$ and \\(y + 2\\) and $$z^2$$ and \\[w^2\\].\n";
    let gfm_html = render_with_extensions(source, SyntaxExtensions::strict_gfm());
    assert!(!gfm_html.contains("class=\"math"), "{gfm_html}");
    assert!(gfm_html.contains("$x + 1$"), "{gfm_html}");

    let math_html = render_with_extensions(source, SyntaxExtensions::MATH);
    assert!(math_html.contains("class=\"math"), "{math_html}");
}

#[test]
fn tags_reject_issue_pairs_hex_shas_and_link_labels_in_obsidian_mode() {
    let source = "\
- WebGL atlas corruption (xterm.js #5847/#5883, not transparency).
- Added async support on commit [#a169b67](https://github.com/tauri-apps/tauri/commit/a169b67).
- Linked tag [#not-a-tag](https://example.com) vs real #valid/tag and #日本語.
";
    let html = render_with_extensions(source, SyntaxExtensions::obsidian_vault());
    assert!(
        !html.contains("<span class=\"tag\">#5847/</span>"),
        "{html}"
    );
    assert!(
        !html.contains("<span class=\"tag\">#a169b67</span>"),
        "{html}"
    );
    assert!(
        !html.contains("<span class=\"tag\">#not-a-tag</span>"),
        "{html}"
    );
    assert!(
        html.contains("<span class=\"tag\">#valid/tag</span>"),
        "{html}"
    );
    assert!(
        html.contains("<span class=\"tag\">#日本語</span>"),
        "{html}"
    );
}

/// A ```math fence is math only when MATH is on. Without it the fence is an
/// ordinary code block in the parse and in the export, never a formula.
#[test]
fn math_fence_is_code_without_the_math_flag() {
    use markdev::md::model::BlockKind;
    use markdev::md::parse_checked_with_extensions;

    let source = "```math\nx^2 + y^2\n```\n";
    let strict = parse_checked_with_extensions(source, SyntaxExtensions::strict_gfm()).unwrap();
    assert!(strict
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::CodeBlock as u16));
    assert!(!strict
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::MathBlock as u16));
    let html = render_with_extensions(source, SyntaxExtensions::strict_gfm());
    assert!(html.contains("<pre"), "{html}");
    assert!(html.contains("x^2 + y^2"), "{html}");
    assert!(!html.contains("<math"), "{html}");

    let with_math = SyntaxExtensions::strict_gfm() | SyntaxExtensions::MATH;
    let parsed = parse_checked_with_extensions(source, with_math).unwrap();
    assert!(parsed
        .blocks
        .iter()
        .any(|b| b.kind == BlockKind::MathBlock as u16));
}
