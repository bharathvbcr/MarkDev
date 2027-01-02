//! A whole vault exported as a linked, searchable static site.
//!
//! Every note becomes a page at the same relative path with an `.html`
//! extension, rendered through the canonical `markdev-html` pipeline with
//! `FileAccess::Vault` confinement. Links between notes point at each other's
//! pages; referenced PDF, audio, and video assets are copied into the output
//! folder; optional folder navigation, backlinks, client-side search, and
//! discovery files (`search-index.json`, `sitemap.xml`, `robots.txt`,
//! `llms.txt`, `rss.xml`) turn a personal vault into a publishable website.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::{
    build_document_prefix, build_theme_and_print_css, document_middle, encode_path_component,
    escape_html_text, render_site_body, render_svg_wrapper_page, svg, svg_wrapper_output_path,
    DialectPolicy, ExportOptions, ExportTheme, FileAccess, LinkBase, SiteLayout, SyntaxExtensions,
    MAX_SOURCE_BYTES,
};

/// Most notes one site export renders.
pub const MAX_SITE_NOTES: usize = 20_000;
/// Most directory entries one site export examines while collecting notes.
const MAX_SITE_SCAN_ENTRIES: usize = 200_000;
/// Largest single non-image asset copied into a site export (64 MiB).
pub const MAX_SITE_ASSET_BYTES: usize = 64 * 1_048_576;
/// Total non-image asset bytes one site export may copy (256 MiB).
pub const MAX_SITE_TOTAL_ASSET_BYTES: usize = 256 * 1_048_576;
/// Maximum serialized byte size of `search-index.json` (4 MiB).
pub const MAX_SITE_SEARCH_INDEX_BYTES: usize = 4 * 1_048_576;

/// How the site exporter chooses `output/index.html`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SiteHomePage {
    /// Render the vault's own `index.md` as `index.html` when present,
    /// falling back to a generated directory listing otherwise.
    #[default]
    PreserveIndex,
    /// Always generate a folder directory listing as `index.html`.
    GenerateDirectory,
    /// Render root `README.md` as `index.html` when present, falling back to
    /// `index.md` or the generated directory listing.
    RedirectToReadme,
}

/// Configuration for [`export_site`] and [`render_site_preview_page`].
/// cbindgen:ignore
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SiteExportOptions {
    /// Allow remote `http(s)` images and media (opt-in, off by default).
    pub remote_media: bool,
    /// Color theme for rendered site pages.
    pub theme: ExportTheme,
    /// Optional public base URL (e.g. `https://docs.example.com`) used in
    /// `sitemap.xml`, `robots.txt`, `llms.txt`, and `rss.xml`.
    pub base_url: Option<String>,
    /// Home page strategy for `index.html`.
    pub home_page: SiteHomePage,
    /// Copy referenced admitted PDF, audio, and video assets into `output/`.
    pub copy_assets: bool,
    /// Render collapsible left folder navigation sidebar on each page.
    pub navigation: bool,
    /// Render compact backlinks section at the bottom of each page.
    pub backlinks: bool,
    /// Emit `search-index.json`, `search-index.js`, and self-hosted `search.js`.
    pub search: bool,
    /// Emit `sitemap.xml` at site root.
    pub sitemap: bool,
    /// Emit `robots.txt` at site root.
    pub robots: bool,
    /// Emit `llms.txt` at site root.
    pub llms_txt: bool,
    /// Emit `rss.xml` at site root.
    pub rss: bool,
    /// How Markdown syntax extensions are selected for exported notes.
    /// Defaults to [`DialectPolicy::Explicit`] with
    /// [`SyntaxExtensions::obsidian_vault()`], the dialect every other surface
    /// renders by default. [`DialectPolicy::AutoDetectVault`] is opt-in: it
    /// enables Obsidian extensions only when `vault_root` directly contains
    /// `.obsidian` and falls back to [`SyntaxExtensions::strict_gfm()`]
    /// otherwise, which drops wikilinks from a plain folder of notes.
    /// The JSON key is `dialect_policy`; see [`DialectPolicy`] for its form.
    pub dialect_policy: DialectPolicy,
}

impl Default for SiteExportOptions {
    fn default() -> Self {
        Self {
            remote_media: false,
            theme: ExportTheme::Auto,
            base_url: None,
            home_page: SiteHomePage::PreserveIndex,
            copy_assets: true,
            navigation: true,
            backlinks: true,
            search: false,
            sitemap: true,
            robots: true,
            llms_txt: true,
            rss: true,
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::obsidian_vault()),
        }
    }
}

/// What a site export did.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct SiteReport {
    /// Pages written, not counting a generated directory index.
    pub pages: usize,
    /// Vault-relative paths of notes that were not exported, with why.
    pub skipped: Vec<String>,
    /// The site's front page.
    pub index: PathBuf,
    /// Whether the vault had more notes than [`MAX_SITE_NOTES`].
    pub truncated: bool,
    /// Non-image vault assets copied into the output directory.
    pub copied_assets: usize,
    /// Site-root discovery and search files generated.
    pub generated_files: Vec<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum SiteExportError {
    /// The vault is not a readable folder.
    VaultUnreadable,
    /// The site would be written over the vault itself.
    OutputIsVault,
    /// The site folder could not be created or written.
    OutputUnwritable(String),
}

/// Most plain-text bytes of one note that reach `search-index.json`.
const SEARCH_BODY_MAX_BYTES: usize = 8 * 1024;

/// What the second pass needs of a note once its body is rendered.
///
/// The body itself is not here. A vault may hold [`MAX_SITE_NOTES`] notes,
/// and keeping every rendered body and its plain text until the last page is
/// assembled held the whole site in memory at once. Pass 1 stages each body
/// on disk ([`StagedBodies`]); this keeps only what navigation, backlinks,
/// search and the discovery files read, each bounded.
struct RenderedNote {
    relative_html: PathBuf,
    /// Forward-slash relative path, e.g. `Projects/Roadmap.html`.
    rel_key: String,
    /// Forward-slash folder path, empty for root.
    folder: String,
    title: String,
    headings: Vec<String>,
    excerpt: String,
    /// The note's plain text cut to [`SEARCH_BODY_MAX_BYTES`] — all the
    /// search index ever takes of it.
    search_text: String,
    linked_notes: BTreeSet<String>,
    mtime_secs: Option<i64>,
}

/// Rendered note bodies parked on disk between the two passes, in a hidden
/// folder inside the output that is removed when this is dropped — on success
/// and on every early return alike.
struct StagedBodies {
    dir: PathBuf,
}

impl StagedBodies {
    fn create(output: &Path) -> Result<Self, SiteExportError> {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = output.join(format!(
            ".markdev-site-staging-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir(&dir).map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        Ok(Self { dir })
    }

    fn path(&self, slot: usize) -> PathBuf {
        self.dir.join(format!("{slot}.html"))
    }

    fn put(&self, slot: usize, body: &str) -> std::io::Result<()> {
        fs::write(self.path(slot), body.as_bytes())
    }

    fn take(&self, slot: usize) -> std::io::Result<String> {
        fs::read_to_string(self.path(slot))
    }
}

impl Drop for StagedBodies {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

#[derive(Clone, Debug)]
struct NavPage {
    rel_key: String,
    title: String,
}

#[derive(Default)]
struct NavFolder {
    pages: Vec<NavPage>,
    subfolders: BTreeMap<String, NavFolder>,
}

#[derive(Serialize)]
struct SearchEntry {
    title: String,
    path: String,
    folder: String,
    headings: Vec<String>,
    excerpt: String,
    body: String,
}

/// Renders every note under `vault_root` into `output_root`.
///
/// `output_root` is created if needed. It may sit inside the vault (its own
/// pages are then skipped when collecting notes) but must not be the vault.
pub fn export_site(
    vault_root: &Path,
    output_root: &Path,
    options: &SiteExportOptions,
) -> Result<SiteReport, SiteExportError> {
    let vault = fs::canonicalize(vault_root).map_err(|_| SiteExportError::VaultUnreadable)?;
    if !vault.is_dir() {
        return Err(SiteExportError::VaultUnreadable);
    }
    fs::create_dir_all(output_root)
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
    let output = fs::canonicalize(output_root)
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
    if output == vault {
        return Err(SiteExportError::OutputIsVault);
    }

    let (notes, svgs, truncated) = collect_vault_entries(&vault, &output);
    let mut report = SiteReport {
        truncated,
        ..SiteReport::default()
    };

    // 1. Write CSP-protected HTML wrappers for linked `.svg` assets.
    for svg_path in svgs {
        let Ok(canonical) = fs::canonicalize(&svg_path) else {
            continue;
        };
        let Ok(relative) = canonical.strip_prefix(&vault) else {
            continue;
        };
        let Some(raw) = read_bounded_file(&canonical, svg::MAX_SVG_BYTES) else {
            continue;
        };
        let Ok(sanitized) = svg::sanitize_svg_checked(&raw, svg::MAX_SVG_BYTES) else {
            continue;
        };
        let wrapper_path = svg_wrapper_output_path(&output, relative);
        let Some(folder) = wrapper_path.parent() else {
            continue;
        };
        if fs::create_dir_all(folder).is_err() {
            continue;
        }
        let title = svg_path
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| "SVG".to_owned());
        let html = render_svg_wrapper_page(&title, &sanitized.bytes);
        let _ = write_atomically(&wrapper_path, html.as_bytes());
    }

    // 2. Pass 1: render note bodies, stage them on disk, and keep only the
    //    metadata pass 2 needs: links, titles, excerpts, and search text.
    let staged = StagedBodies::create(&output)?;
    let mut rendered_notes: Vec<RenderedNote> = Vec::with_capacity(notes.len());
    let mut referenced_assets: BTreeSet<PathBuf> = BTreeSet::new();

    for note in notes {
        let Ok(relative) = note.strip_prefix(&vault) else {
            continue;
        };
        let relative = relative.to_path_buf();
        let display = relative.to_string_lossy().replace('\\', "/");
        let Some(source) = read_note(&note) else {
            report
                .skipped
                .push(format!("{display}: unreadable or too large"));
            continue;
        };
        let relative_html = relative.with_extension("html");
        let page = output.join(&relative_html);
        let Some(folder_path) = page.parent() else {
            continue;
        };
        let stem_title = note
            .file_stem()
            .map(|stem| stem.to_string_lossy().into_owned())
            .unwrap_or_else(|| display.clone());
        let export_opts = ExportOptions {
            asset_base: note.parent(),
            vault_root: Some(&vault),
            link_base: LinkBase::Directory(folder_path),
            site: Some(SiteLayout {
                vault_root: &vault,
                output_root: &output,
            }),
            file_access: FileAccess::Vault,
            remote_media: options.remote_media,
            max_embedded_bytes: None,
            theme: options.theme,
            copy_assets: options.copy_assets,
            dialect_policy: options.dialect_policy,
            ..Default::default()
        };
        let body = match render_site_body(&source, &export_opts) {
            Ok(body) => body,
            Err(error) => {
                report.skipped.push(format!("{display}: {error:?}"));
                continue;
            }
        };
        for asset in body.referenced_assets {
            referenced_assets.insert(asset);
        }
        let rel_key = normalize_rel_path(&relative_html);
        let folder = relative_html
            .parent()
            .map(normalize_rel_path)
            .unwrap_or_default();
        let title = resolve_note_title(body.frontmatter.as_deref(), &body.headings, &stem_title);
        let plain_text = html_to_plain_text(&body.html);
        let excerpt = build_excerpt(&plain_text, 180);
        let search_text = truncate_utf8(&plain_text, SEARCH_BODY_MAX_BYTES).to_owned();
        drop(plain_text);
        if let Err(error) = staged.put(rendered_notes.len(), &body.html) {
            report.skipped.push(format!("{display}: {error}"));
            continue;
        }
        let headings = body.headings.into_iter().map(|h| h.text).collect();
        let linked_notes = body
            .linked_notes
            .into_iter()
            .map(|p| normalize_rel_path(&p))
            .collect();
        let mtime_secs = file_mtime_secs(&note);

        rendered_notes.push(RenderedNote {
            relative_html,
            rel_key,
            folder,
            title,
            headings,
            excerpt,
            search_text,
            linked_notes,
            mtime_secs,
        });
    }

    // 3. Build backlink reverse map & folder navigation tree.
    let known_keys: BTreeSet<&str> = rendered_notes.iter().map(|n| n.rel_key.as_str()).collect();
    let mut backlinks_map: BTreeMap<String, Vec<NavPage>> = BTreeMap::new();
    for note in &rendered_notes {
        for target in &note.linked_notes {
            if target != &note.rel_key && known_keys.contains(target.as_str()) {
                backlinks_map
                    .entry(target.clone())
                    .or_default()
                    .push(NavPage {
                        rel_key: note.rel_key.clone(),
                        title: note.title.clone(),
                    });
            }
        }
    }
    for entries in backlinks_map.values_mut() {
        entries.sort_by(|a, b| {
            a.title
                .cmp(&b.title)
                .then_with(|| a.rel_key.cmp(&b.rel_key))
        });
        entries.dedup_by(|a, b| a.rel_key == b.rel_key);
    }

    let site_title = vault
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "Vault".to_owned());

    let nav_tree = build_nav_tree(&rendered_notes);
    let has_index_note = rendered_notes
        .iter()
        .any(|n| n.rel_key.eq_ignore_ascii_case("index.html"));
    let readme_index = rendered_notes
        .iter()
        .position(|n| n.rel_key.eq_ignore_ascii_case("readme.html"));

    // 4. Pass 2: assemble full site pages and write atomically.
    let mut written_for_index: Vec<(PathBuf, String)> = Vec::new();
    for (slot, note) in rendered_notes.iter().enumerate() {
        let is_index_file = note.rel_key.eq_ignore_ascii_case("index.html");
        // If user explicitly chose GenerateDirectory, skip writing index.md to index.html
        // so the generated directory takes index.html cleanly.
        if is_index_file && options.home_page == SiteHomePage::GenerateDirectory {
            continue;
        }
        let page_path = if is_index_file {
            output.join("index.html")
        } else {
            output.join(&note.relative_html)
        };
        let Some(folder_path) = page_path.parent() else {
            continue;
        };
        if let Err(error) = fs::create_dir_all(folder_path) {
            report.skipped.push(format!("{}: {error}", note.rel_key));
            continue;
        }
        let backlinks = backlinks_map
            .get(&note.rel_key)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let body_html = match staged.take(slot) {
            Ok(body_html) => body_html,
            Err(error) => {
                report.skipped.push(format!("{}: {error}", note.rel_key));
                continue;
            }
        };
        let full_html = assemble_site_page(
            &site_title,
            &note.title,
            &note.rel_key,
            &body_html,
            &nav_tree,
            backlinks,
            options,
            options.search,
        );
        if let Err(error) = write_atomically(&page_path, full_html.as_bytes()) {
            report.skipped.push(format!("{}: {error}", note.rel_key));
            continue;
        }
        report.pages += 1;
        written_for_index.push((note.relative_html.clone(), note.title.clone()));
    }

    // 5. Write `index.html` according to home_page strategy.
    let index_path = output.join("index.html");
    match options.home_page {
        SiteHomePage::PreserveIndex if has_index_note => {
            // Already written from the vault's `index.md` above.
        }
        SiteHomePage::RedirectToReadme if readme_index.is_some() => {
            let slot = readme_index.unwrap();
            let readme = &rendered_notes[slot];
            let body_html = staged
                .take(slot)
                .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
            let backlinks = backlinks_map
                .get(&readme.rel_key)
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let full_html = assemble_site_page(
                &site_title,
                &readme.title,
                "index.html",
                &body_html,
                &nav_tree,
                backlinks,
                options,
                options.search,
            );
            write_atomically(&index_path, full_html.as_bytes())
                .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        }
        _ => {
            let index_md = index_markdown(&site_title, &written_for_index);
            let index_opts = ExportOptions {
                remote_media: options.remote_media,
                theme: options.theme,
                dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::strict_gfm()),
                file_access: FileAccess::None,
                ..Default::default()
            };
            let index_body = render_site_body(&index_md, &index_opts)
                .map_err(|e| SiteExportError::OutputUnwritable(format!("{e:?}")))?;
            let full_html = assemble_site_page(
                &site_title,
                &site_title,
                "index.html",
                &index_body.html,
                &nav_tree,
                &[],
                options,
                options.search,
            );
            write_atomically(&index_path, full_html.as_bytes())
                .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        }
    }
    report.index = index_path;
    drop(staged);

    // 6. Copy referenced admitted non-image assets into `output/` within bounds.
    if options.copy_assets {
        let mut total_copied_bytes: usize = 0;
        for rel in referenced_assets {
            let source_candidate = vault.join(&rel);
            let Ok(canonical) = fs::canonicalize(&source_candidate) else {
                continue;
            };
            let Ok(admitted_rel) = canonical.strip_prefix(&vault) else {
                continue;
            };
            let Ok(meta) = fs::metadata(&canonical) else {
                continue;
            };
            if !meta.is_file() {
                continue;
            }
            let size = meta.len() as usize;
            if size > MAX_SITE_ASSET_BYTES
                || total_copied_bytes.saturating_add(size) > MAX_SITE_TOTAL_ASSET_BYTES
            {
                continue;
            }
            let Some(bytes) = read_bounded_file(&canonical, MAX_SITE_ASSET_BYTES) else {
                continue;
            };
            let dest = output.join(admitted_rel);
            if let Some(parent) = dest.parent() {
                if fs::create_dir_all(parent).is_err() {
                    continue;
                }
            }
            if write_atomically(&dest, &bytes).is_ok() {
                total_copied_bytes = total_copied_bytes.saturating_add(bytes.len());
                report.copied_assets += 1;
            }
        }
    }

    // 7. Emit client-side search index and script when enabled.
    if options.search {
        let search_json = build_search_index_json(&rendered_notes);
        write_atomically(&output.join("search-index.json"), search_json.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        report.generated_files.push("search-index.json".to_owned());

        let search_data_js = build_search_index_js(&search_json);
        write_atomically(&output.join("search-index.js"), search_data_js.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        report.generated_files.push("search-index.js".to_owned());

        write_atomically(&output.join("search.js"), SITE_SEARCH_JS.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        report.generated_files.push("search.js".to_owned());
    }

    // 8. Emit discovery files at site root.
    let normalized_base = normalize_base_url(options.base_url.as_deref());
    if options.sitemap {
        let xml = build_sitemap_xml(&rendered_notes, has_index_note, normalized_base.as_deref());
        write_atomically(&output.join("sitemap.xml"), xml.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        report.generated_files.push("sitemap.xml".to_owned());
    }
    if options.robots {
        let robots = build_robots_txt(normalized_base.as_deref(), options.sitemap);
        write_atomically(&output.join("robots.txt"), robots.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        report.generated_files.push("robots.txt".to_owned());
    }
    if options.llms_txt {
        let llms = build_llms_txt(&site_title, &rendered_notes, normalized_base.as_deref());
        write_atomically(&output.join("llms.txt"), llms.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        report.generated_files.push("llms.txt".to_owned());
    }
    if options.rss {
        let rss = build_rss_xml(&site_title, &rendered_notes, normalized_base.as_deref());
        write_atomically(&output.join("rss.xml"), rss.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        report.generated_files.push("rss.xml".to_owned());
    }

    Ok(report)
}

/// Renders a single in-memory preview page of the vault website (used by the
/// Export Studio Live Preview without writing the full site to disk).
pub fn render_site_preview_page(
    vault_root: &Path,
    active_note: Option<&Path>,
    options: &SiteExportOptions,
) -> Result<String, SiteExportError> {
    let vault = fs::canonicalize(vault_root).map_err(|_| SiteExportError::VaultUnreadable)?;
    if !vault.is_dir() {
        return Err(SiteExportError::VaultUnreadable);
    }
    // Use a synthetic non-existent output path so nothing inside the vault is skipped.
    let synthetic_output = vault.join(".markdev-preview-virtual");
    let (notes, _svgs, _truncated) = collect_vault_entries(&vault, &synthetic_output);

    let site_title = vault
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "Vault".to_owned());

    // Build lightweight nav metadata for all notes in the vault.
    let mut nav_notes: Vec<RenderedNote> = Vec::with_capacity(notes.len().min(500));
    let mut target_note_path: Option<PathBuf> = None;
    let active_canonical = active_note.and_then(|p| fs::canonicalize(p).ok());

    for note in &notes {
        let Ok(relative) = note.strip_prefix(&vault) else {
            continue;
        };
        let relative_html = relative.with_extension("html");
        let rel_key = normalize_rel_path(&relative_html);
        let folder = relative_html
            .parent()
            .map(normalize_rel_path)
            .unwrap_or_default();
        let title = note
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| rel_key.clone());

        if let Some(active) = &active_canonical {
            if fs::canonicalize(note).ok().as_ref() == Some(active) {
                target_note_path = Some(note.clone());
            }
        } else if target_note_path.is_none()
            && ((options.home_page == SiteHomePage::PreserveIndex
                && rel_key.eq_ignore_ascii_case("index.html"))
                || (options.home_page == SiteHomePage::RedirectToReadme
                    && rel_key.eq_ignore_ascii_case("readme.html")))
        {
            target_note_path = Some(note.clone());
        }

        nav_notes.push(RenderedNote {
            relative_html,
            rel_key,
            folder,
            title,
            headings: Vec::new(),
            excerpt: String::new(),
            search_text: String::new(),
            linked_notes: BTreeSet::new(),
            mtime_secs: None,
        });
    }

    let nav_tree = build_nav_tree(&nav_notes);

    if options.home_page == SiteHomePage::GenerateDirectory && active_canonical.is_none() {
        target_note_path = None;
    }

    let (page_title, rel_key, body_html, backlinks) = if let Some(note_path) = target_note_path {
        let relative = note_path
            .strip_prefix(&vault)
            .unwrap_or(&note_path)
            .to_path_buf();
        let relative_html = relative.with_extension("html");
        let rel_key = normalize_rel_path(&relative_html);
        let source = read_note(&note_path).unwrap_or_default();
        let stem_title = note_path
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| site_title.clone());
        let export_opts = ExportOptions {
            asset_base: note_path.parent(),
            vault_root: Some(&vault),
            link_base: LinkBase::NoteFolder,
            site: Some(SiteLayout {
                vault_root: &vault,
                output_root: &synthetic_output,
            }),
            file_access: FileAccess::Vault,
            remote_media: options.remote_media,
            max_embedded_bytes: Some(2 * 1_048_576),
            theme: options.theme,
            copy_assets: options.copy_assets,
            dialect_policy: options.dialect_policy,
            ..Default::default()
        };
        let body = render_site_body(&source, &export_opts)
            .map_err(|e| SiteExportError::OutputUnwritable(format!("{e:?}")))?;
        let title = resolve_note_title(body.frontmatter.as_deref(), &body.headings, &stem_title);

        // Quick backlink scan for preview (bounded to first 200 notes for <1s responsiveness).
        let mut preview_backlinks = Vec::new();
        if options.backlinks {
            let needle_stem = note_path
                .file_stem()
                .map(|s| s.to_string_lossy().to_ascii_lowercase())
                .unwrap_or_default();
            for other in notes.iter().take(200) {
                if other == &note_path {
                    continue;
                }
                let Some(other_src) = read_note(other) else {
                    continue;
                };
                if !needle_stem.is_empty() && other_src.to_ascii_lowercase().contains(&needle_stem)
                {
                    if let Ok(other_rel) = other.strip_prefix(&vault) {
                        let other_html = normalize_rel_path(&other_rel.with_extension("html"));
                        let other_title = other
                            .file_stem()
                            .map(|s| s.to_string_lossy().into_owned())
                            .unwrap_or_else(|| other_html.clone());
                        preview_backlinks.push(NavPage {
                            rel_key: other_html,
                            title: other_title,
                        });
                    }
                }
                if preview_backlinks.len() >= 12 {
                    break;
                }
            }
        }
        (title, rel_key, body.html, preview_backlinks)
    } else {
        let written: Vec<(PathBuf, String)> = nav_notes
            .iter()
            .map(|n| (n.relative_html.clone(), n.title.clone()))
            .collect();
        let index_md = index_markdown(&site_title, &written);
        let index_opts = ExportOptions {
            remote_media: options.remote_media,
            theme: options.theme,
            dialect_policy: DialectPolicy::Explicit(SyntaxExtensions::strict_gfm()),
            file_access: FileAccess::None,
            ..Default::default()
        };
        let body = render_site_body(&index_md, &index_opts)
            .map_err(|e| SiteExportError::OutputUnwritable(format!("{e:?}")))?;
        (
            site_title.clone(),
            "index.html".to_owned(),
            body.html,
            Vec::new(),
        )
    };

    // Preview HTML stays script-free in WKWebView while still showing the search bar UI.
    Ok(assemble_site_page(
        &site_title,
        &page_title,
        &rel_key,
        &body_html,
        &nav_tree,
        &backlinks,
        options,
        false,
    ))
}

#[allow(clippy::too_many_arguments)]
fn assemble_site_page(
    site_title: &str,
    page_title: &str,
    rel_key: &str,
    body_html: &str,
    nav_tree: &NavFolder,
    backlinks: &[NavPage],
    options: &SiteExportOptions,
    include_search_scripts: bool,
) -> String {
    let depth = rel_key.matches('/').count();
    let root_prefix = "../".repeat(depth);
    let policy = crate::ExportSecurityPolicy::new(
        FileAccess::Vault,
        options.remote_media,
        include_search_scripts,
    );
    let prefix = build_document_prefix(policy, options.theme);
    let extra_css = build_theme_and_print_css(options.theme, None, None);

    let full_title = if page_title == site_title {
        escape_html_text(page_title)
    } else {
        format!(
            "{} — {}",
            escape_html_text(page_title),
            escape_html_text(site_title)
        )
    };

    let mut out = String::with_capacity(body_html.len() + 8192);
    out.push_str(&prefix);
    out.push_str(&full_title);
    out.push_str(document_middle());
    out.push_str("<style>\n");
    out.push_str(SITE_CHROME_CSS);
    if !extra_css.is_empty() {
        out.push_str(&extra_css);
    }
    out.push_str("</style>\n</head>\n<body class=\"markdev-site\" data-site-root=\"");
    out.push_str(&escape_html_text(&root_prefix));
    out.push_str("\">\n");
    out.push_str("<a class=\"site-skip-link\" href=\"#main-content\">Skip to main content</a>\n");

    if options.navigation || options.search {
        out.push_str("<header class=\"site-header\">\n<a class=\"site-brand\" href=\"");
        out.push_str(&escape_html_text(&format!("{root_prefix}index.html")));
        out.push_str("\">");
        out.push_str(&escape_html_text(site_title));
        out.push_str("</a>\n");
        if options.search {
            out.push_str(
                "<div class=\"site-search\">\n\
<input id=\"markdev-search-input\" type=\"search\" placeholder=\"Search vault…\" aria-label=\"Search vault\" autocomplete=\"off\" role=\"combobox\" aria-autocomplete=\"list\" aria-controls=\"markdev-search-results\" aria-expanded=\"false\" aria-activedescendant=\"\">\n\
<div id=\"markdev-search-status\" class=\"sr-only\" role=\"status\" aria-live=\"polite\" aria-atomic=\"true\"></div>\n\
<div id=\"markdev-search-results\" class=\"site-search-results\" role=\"listbox\" aria-label=\"Search results\" hidden></div>\n\
</div>\n",
            );
        }
        out.push_str("</header>\n");
    }

    out.push_str("<div class=\"site-shell\">\n");
    if options.navigation {
        out.push_str("<nav class=\"site-nav\" aria-label=\"Vault Navigation\">\n");
        let home_href = format!("{root_prefix}index.html");
        let home_active = if rel_key.eq_ignore_ascii_case("index.html") {
            " class=\"site-nav-link active\" aria-current=\"page\""
        } else {
            " class=\"site-nav-link\""
        };
        out.push_str(&format!(
            "<a href=\"{}\"{home_active}>Overview</a>\n",
            escape_html_text(&home_href)
        ));
        render_nav_folder(nav_tree, &root_prefix, rel_key, &mut out);
        out.push_str("</nav>\n");
    }

    out.push_str("<main id=\"main-content\" class=\"site-main\" tabindex=\"-1\">\n<article class=\"site-article\">\n");
    out.push_str(body_html);
    out.push_str("</article>\n");

    if options.backlinks && !backlinks.is_empty() {
        out.push_str("<section class=\"site-backlinks\" aria-label=\"Backlinks\">\n");
        out.push_str("<h2>Backlinks</h2>\n<ul>\n");
        for link in backlinks {
            let href = format!("{root_prefix}{}", encode_rel_path(&link.rel_key));
            out.push_str(&format!(
                "<li><a href=\"{}\">{}</a></li>\n",
                escape_html_text(&href),
                escape_html_text(&link.title)
            ));
        }
        out.push_str("</ul>\n</section>\n");
    }

    out.push_str("</main>\n</div>\n");

    if include_search_scripts {
        let index_src = escape_html_text(&format!("{root_prefix}search-index.js"));
        let script_src = escape_html_text(&format!("{root_prefix}search.js"));
        out.push_str(&format!(
            "<script src=\"{index_src}\" defer></script>\n<script src=\"{script_src}\" defer></script>\n"
        ));
    }

    out.push_str("</body>\n</html>\n");
    crate::a11y::normalize_html_bounded(&out, crate::MAX_OUTPUT_BYTES).unwrap_or(out)
}

fn build_nav_tree(notes: &[RenderedNote]) -> NavFolder {
    let mut root = NavFolder::default();
    for note in notes {
        if note.rel_key.eq_ignore_ascii_case("index.html") {
            continue;
        }
        let mut current = &mut root;
        if !note.folder.is_empty() {
            for segment in note.folder.split('/') {
                if !segment.is_empty() {
                    current = current.subfolders.entry(segment.to_owned()).or_default();
                }
            }
        }
        current.pages.push(NavPage {
            rel_key: note.rel_key.clone(),
            title: note.title.clone(),
        });
    }
    sort_nav_folder(&mut root);
    root
}

fn sort_nav_folder(folder: &mut NavFolder) {
    folder.pages.sort_by(|a, b| {
        a.title
            .cmp(&b.title)
            .then_with(|| a.rel_key.cmp(&b.rel_key))
    });
    for sub in folder.subfolders.values_mut() {
        sort_nav_folder(sub);
    }
}

fn render_nav_folder(folder: &NavFolder, root_prefix: &str, active_key: &str, out: &mut String) {
    for page in &folder.pages {
        let href = format!("{root_prefix}{}", encode_rel_path(&page.rel_key));
        let attrs = if page.rel_key == active_key {
            " class=\"site-nav-link active\" aria-current=\"page\""
        } else {
            " class=\"site-nav-link\""
        };
        out.push_str(&format!(
            "<a href=\"{}\"{attrs}>{}</a>\n",
            escape_html_text(&href),
            escape_html_text(&page.title)
        ));
    }
    for (name, sub) in &folder.subfolders {
        out.push_str("<details class=\"site-nav-folder\" open>\n<summary>");
        out.push_str(&escape_html_text(name));
        out.push_str("</summary>\n<div class=\"site-nav-children\">\n");
        render_nav_folder(sub, root_prefix, active_key, out);
        out.push_str("</div>\n</details>\n");
    }
}

fn build_search_index_json(notes: &[RenderedNote]) -> String {
    let mut entries: Vec<SearchEntry> = Vec::with_capacity(notes.len());
    let mut used_bytes: usize = 2; // `[]`

    for note in notes {
        let remaining = MAX_SITE_SEARCH_INDEX_BYTES.saturating_sub(used_bytes);
        if remaining < 256 {
            break;
        }
        let max_body = remaining.saturating_sub(256).min(SEARCH_BODY_MAX_BYTES);
        let body = truncate_utf8(&note.search_text, max_body).to_owned();
        let entry = SearchEntry {
            title: note.title.clone(),
            path: encode_rel_path(&note.rel_key),
            folder: note.folder.clone(),
            headings: note.headings.clone(),
            excerpt: note.excerpt.clone(),
            body,
        };
        let Ok(serialized) = serde_json::to_string(&entry) else {
            continue;
        };
        if used_bytes.saturating_add(serialized.len() + 1) > MAX_SITE_SEARCH_INDEX_BYTES {
            break;
        }
        used_bytes = used_bytes.saturating_add(serialized.len() + 1);
        entries.push(entry);
    }

    serde_json::to_string(&entries).unwrap_or_else(|_| "[]".to_owned())
}

fn build_search_index_js(search_json: &str) -> String {
    let safe_js = search_json
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029");
    format!("window.__MARKDEV_SEARCH_INDEX__ = {safe_js};\n")
}

fn build_sitemap_xml(
    notes: &[RenderedNote],
    has_index_note: bool,
    base_url: Option<&str>,
) -> String {
    let mut xml = String::from(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n",
    );
    if !has_index_note {
        let loc = page_url(base_url, "index.html");
        xml.push_str(&format!(
            "  <url>\n    <loc>{}</loc>\n  </url>\n",
            escape_xml(&loc)
        ));
    }
    for note in notes {
        let loc = page_url(base_url, &encode_rel_path(&note.rel_key));
        xml.push_str("  <url>\n");
        xml.push_str(&format!("    <loc>{}</loc>\n", escape_xml(&loc)));
        if let Some(secs) = note.mtime_secs {
            xml.push_str(&format!(
                "    <lastmod>{}</lastmod>\n",
                format_iso_date(secs)
            ));
        }
        xml.push_str("  </url>\n");
    }
    xml.push_str("</urlset>\n");
    xml
}

fn build_robots_txt(base_url: Option<&str>, include_sitemap: bool) -> String {
    let mut out = String::from("User-agent: *\nAllow: /\n");
    if include_sitemap {
        let sitemap_url = page_url(base_url, "sitemap.xml");
        out.push_str(&format!("Sitemap: {sitemap_url}\n"));
    }
    out
}

fn build_llms_txt(site_title: &str, notes: &[RenderedNote], base_url: Option<&str>) -> String {
    let mut out = format!(
        "# {site_title}\n\n> Static documentation site exported by MarkDev.\n\n## Pages\n\n"
    );
    for note in notes {
        let url = page_url(base_url, &encode_rel_path(&note.rel_key));
        if note.excerpt.is_empty() {
            out.push_str(&format!("- [{}]({url})\n", note.title));
        } else {
            out.push_str(&format!("- [{}]({url}): {}\n", note.title, note.excerpt));
        }
    }
    out
}

fn build_rss_xml(site_title: &str, notes: &[RenderedNote], base_url: Option<&str>) -> String {
    let site_link = base_url.unwrap_or("/");
    let mut xml = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<rss version=\"2.0\">\n\
<channel>\n\
  <title>{}</title>\n\
  <link>{}</link>\n\
  <description>Static site exported from {} by MarkDev</description>\n",
        escape_xml(site_title),
        escape_xml(site_link),
        escape_xml(site_title),
    );
    let mut sorted: Vec<&RenderedNote> = notes.iter().collect();
    sorted.sort_by(|a, b| {
        b.mtime_secs
            .cmp(&a.mtime_secs)
            .then_with(|| a.rel_key.cmp(&b.rel_key))
    });
    for note in sorted.into_iter().take(50) {
        let link = page_url(base_url, &encode_rel_path(&note.rel_key));
        xml.push_str("  <item>\n");
        xml.push_str(&format!("    <title>{}</title>\n", escape_xml(&note.title)));
        xml.push_str(&format!("    <link>{}</link>\n", escape_xml(&link)));
        xml.push_str(&format!("    <guid>{}</guid>\n", escape_xml(&link)));
        if !note.excerpt.is_empty() {
            xml.push_str(&format!(
                "    <description>{}</description>\n",
                escape_xml(&note.excerpt)
            ));
        }
        if let Some(secs) = note.mtime_secs {
            xml.push_str(&format!(
                "    <pubDate>{}</pubDate>\n",
                format_rfc2822_date(secs)
            ));
        }
        xml.push_str("  </item>\n");
    }
    xml.push_str("</channel>\n</rss>\n");
    xml
}

fn normalize_base_url(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if !(lower.starts_with("https://") || lower.starts_with("http://")) {
        return None;
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '<' | '>' | '"' | '\''))
    {
        return None;
    }
    Some(trimmed.to_owned())
}

fn page_url(base_url: Option<&str>, encoded_rel: &str) -> String {
    match base_url {
        Some(base) => format!("{base}/{encoded_rel}"),
        None => format!("/{encoded_rel}"),
    }
}

fn normalize_rel_path(path: &Path) -> String {
    path.to_string_lossy().replace('\\', "/")
}

fn encode_rel_path(rel_key: &str) -> String {
    rel_key
        .split('/')
        .map(encode_path_component)
        .collect::<Vec<_>>()
        .join("/")
}

fn resolve_note_title(
    frontmatter: Option<&str>,
    headings: &[crate::FragmentHeading],
    fallback: &str,
) -> String {
    if let Some(fm) = frontmatter {
        for line in fm.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed
                .strip_prefix("title:")
                .or_else(|| trimmed.strip_prefix("Title:"))
            {
                let value = rest.trim().trim_matches(|c| c == '"' || c == '\'').trim();
                if !value.is_empty() {
                    return value.to_owned();
                }
            }
        }
    }
    if let Some(h1) = headings
        .iter()
        .find(|h| h.level == 1 && !h.text.trim().is_empty())
    {
        return h1.text.trim().to_owned();
    }
    fallback.to_owned()
}

fn html_to_plain_text(html: &str) -> String {
    let mut out = String::with_capacity(html.len() / 2);
    let mut in_tag = false;
    let mut last_space = true;
    for ch in html.chars() {
        match ch {
            '<' => {
                in_tag = true;
                if !last_space {
                    out.push(' ');
                    last_space = true;
                }
            }
            '>' => {
                in_tag = false;
            }
            _ if !in_tag => {
                if ch.is_whitespace() {
                    if !last_space {
                        out.push(' ');
                        last_space = true;
                    }
                } else {
                    out.push(ch);
                    last_space = false;
                }
            }
            _ => {}
        }
    }
    out.replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .trim()
        .to_owned()
}

fn build_excerpt(plain: &str, max_chars: usize) -> String {
    let mut out = String::new();
    for (i, ch) in plain.chars().enumerate() {
        if i >= max_chars {
            out.push('…');
            break;
        }
        out.push(ch);
    }
    out
}

fn truncate_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

fn escape_xml(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

fn file_mtime_secs(path: &Path) -> Option<i64> {
    let modified = fs::metadata(path).ok()?.modified().ok()?;
    let duration = modified.duration_since(UNIX_EPOCH).ok()?;
    Some(duration.as_secs() as i64)
}

/// Converts Unix timestamp seconds into `(year, month, day, hour, minute, second, weekday)`.
/// Uses Howard Hinnant's civil-from-days algorithm (zero external dependencies).
fn unix_to_utc(secs: i64) -> (i64, u32, u32, u32, u32, u32, u32) {
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400) as u32;
    let hour = rem / 3600;
    let minute = (rem % 3600) / 60;
    let second = rem % 60;
    let weekday = (days + 4).rem_euclid(7) as u32; // 0 = Sunday

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let year = if m <= 2 { y + 1 } else { y };
    (year, m, d, hour, minute, second, weekday)
}

fn format_iso_date(secs: i64) -> String {
    let (y, m, d, _, _, _, _) = unix_to_utc(secs);
    format!("{y:04}-{m:02}-{d:02}")
}

fn format_rfc2822_date(secs: i64) -> String {
    const DAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let (y, m, d, hh, mm, ss, wd) = unix_to_utc(secs);
    let day_name = DAYS.get(wd as usize).copied().unwrap_or("Thu");
    let month_name = MONTHS
        .get(m.saturating_sub(1) as usize)
        .copied()
        .unwrap_or("Jan");
    format!("{day_name}, {d:02} {month_name} {y:04} {hh:02}:{mm:02}:{ss:02} +0000")
}

/// Every Markdown note and `.svg` asset in the vault, sorted, skipping hidden
/// folders, `node_modules`, and the site folder itself.
fn collect_vault_entries(vault: &Path, output: &Path) -> (Vec<PathBuf>, Vec<PathBuf>, bool) {
    let mut notes = Vec::new();
    let mut svgs = Vec::new();
    let mut queue = VecDeque::from([vault.to_path_buf()]);
    let mut seen = 0usize;
    while let Some(dir) = queue.pop_front() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        let mut entries: Vec<_> = entries.flatten().collect();
        entries.sort_by_key(|entry| entry.file_name());
        for entry in entries {
            seen += 1;
            if seen > MAX_SITE_SCAN_ENTRIES {
                notes.sort();
                svgs.sort();
                return (notes, svgs, true);
            }
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.starts_with('.') || name == "node_modules" {
                continue;
            }
            let path = entry.path();
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            if kind.is_dir() {
                if path != output {
                    queue.push_back(path);
                }
            } else if kind.is_file() {
                let lower = name.to_ascii_lowercase();
                if lower.ends_with(".md") || lower.ends_with(".markdown") {
                    if notes.len() >= MAX_SITE_NOTES {
                        notes.sort();
                        svgs.sort();
                        return (notes, svgs, true);
                    }
                    notes.push(path);
                } else if lower.ends_with(".svg") && svgs.len() < MAX_SITE_NOTES {
                    svgs.push(path);
                }
            }
        }
    }
    notes.sort();
    svgs.sort();
    (notes, svgs, false)
}

fn read_bounded_file(path: &Path, max_bytes: usize) -> Option<Vec<u8>> {
    let file = fs::File::open(path).ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.len() > max_bytes as u64 {
        return None;
    }
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    file.take(max_bytes as u64 + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() > max_bytes {
        return None;
    }
    Some(bytes)
}

fn read_note(path: &Path) -> Option<String> {
    let bytes = read_bounded_file(path, MAX_SOURCE_BYTES)?;
    String::from_utf8(bytes).ok()
}

/// Writes beside the destination and renames over it, so a failed export
/// never leaves a half-written page behind.
fn write_atomically(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    let temporary = path.with_file_name(format!(".{name}.{}.{nanos}.tmp", std::process::id()));
    let result = (|| {
        let mut file = fs::File::create(&temporary)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

/// The front page: every note by folder, linking to its page.
fn index_markdown(title: &str, pages: &[(PathBuf, String)]) -> String {
    let mut folders: BTreeMap<String, Vec<(String, String)>> = BTreeMap::new();
    for (relative, name) in pages {
        let folder = relative
            .parent()
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or_default();
        let href: Vec<String> = relative
            .components()
            .map(|c| encode_path_component(&c.as_os_str().to_string_lossy()))
            .collect();
        folders
            .entry(folder)
            .or_default()
            .push((escape_markdown(name), href.join("/")));
    }
    let mut markdown = format!("# {}\n\n", escape_markdown(title));
    markdown.push_str(&format!(
        "{} {}\n\n",
        pages.len(),
        if pages.len() == 1 { "note" } else { "notes" }
    ));
    for (folder, entries) in folders {
        if !folder.is_empty() {
            markdown.push_str(&format!("## {}\n\n", escape_markdown(&folder)));
        }
        for (name, href) in entries {
            markdown.push_str(&format!("- [{name}](<{href}>)\n"));
        }
        markdown.push('\n');
    }
    markdown
}

/// Escapes text so Markdown reads it literally.
fn escape_markdown(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for character in text.chars() {
        if "\\`*_{}[]<>()#+-.!|~=%^$".contains(character) {
            out.push('\\');
        }
        out.push(character);
    }
    out
}

const SITE_CHROME_CSS: &str = r#"body.markdev-site { max-width: none; margin: 0; padding: 0; min-height: 100vh; display: flex; flex-direction: column; }
.site-skip-link { position: absolute; left: -9999px; top: auto; width: 1px; height: 1px; overflow: hidden; }
.site-skip-link:focus, .site-skip-link:focus-visible { position: fixed; left: 1rem; top: .75rem; width: auto; height: auto; overflow: visible; z-index: 100; padding: .5rem .9rem; border-radius: 7px; background: var(--bg); color: var(--link); border: 2px solid var(--link); font-weight: 600; text-decoration: none; box-shadow: 0 4px 16px rgba(0, 0, 0, .18); outline: 2px solid var(--link); outline-offset: 2px; }
.sr-only { position: absolute; width: 1px; height: 1px; padding: 0; margin: -1px; overflow: hidden; clip: rect(0, 0, 0, 0); white-space: nowrap; border: 0; }
.site-header { position: sticky; top: 0; z-index: 20; display: flex; align-items: center; justify-content: space-between; gap: 1rem; padding: .7rem 1.25rem; background: var(--bg); border-bottom: 1px solid var(--border); }
.site-brand { font-weight: 650; font-size: 1rem; color: var(--text); text-decoration: none; white-space: nowrap; }
.site-brand:hover { color: var(--link); }
.site-brand:focus-visible, .site-nav-link:focus-visible, .site-nav-folder > summary:focus-visible, .site-search input:focus-visible, .site-search-item:focus-visible { outline: 2px solid var(--link); outline-offset: 2px; }
.site-search { position: relative; width: min(280px, 50vw); }
.site-search input { width: 100%; padding: .38rem .7rem; border: 1px solid var(--border); border-radius: 7px; background: var(--subtle); color: var(--text); font: inherit; font-size: .88rem; }
.site-search input::placeholder { color: var(--muted); opacity: 1; }
.site-search input:focus { outline: 2px solid var(--link); outline-offset: -1px; background: var(--bg); }
.site-search-results { position: absolute; top: calc(100% + 6px); right: 0; width: min(380px, 85vw); max-height: 60vh; overflow-y: auto; background: var(--bg); border: 1px solid var(--border); border-radius: 10px; box-shadow: 0 12px 32px rgba(0, 0, 0, .14); padding: .35rem; z-index: 30; }
.site-search-item { display: block; padding: .5rem .65rem; border-radius: 7px; color: var(--text); text-decoration: none; }
.site-search-item:hover, .site-search-item:focus, .site-search-item[aria-selected="true"] { background: var(--subtle); text-decoration: none; }
.site-search-item[aria-selected="true"] { outline: 2px solid var(--link); outline-offset: -2px; }
.site-brand:focus-visible, .site-nav-link:focus-visible, .site-nav-folder > summary:focus-visible, .site-search input:focus-visible, .site-search-item:focus-visible { outline: 2px solid var(--link); outline-offset: 2px; }
.site-search-item-title { font-weight: 600; font-size: .9rem; color: var(--link); }
.site-search-item-meta { font-size: .75rem; color: var(--muted); }
.site-search-item-excerpt { font-size: .8rem; color: var(--muted); margin-top: .15rem; display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
.site-search-empty { padding: .6rem .75rem; font-size: .85rem; color: var(--muted); }
.site-shell { display: flex; flex: 1; min-height: 0; }
.site-nav { width: 250px; flex: none; padding: 1rem .85rem; border-right: 1px solid var(--border); background: var(--subtle); overflow-y: auto; font-size: .9rem; }
.site-nav-link { display: block; padding: .28rem .55rem; border-radius: 6px; color: var(--text); text-decoration: none; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.site-nav-link:hover { background: color-mix(in srgb, var(--link) 10%, transparent); text-decoration: none; }
.site-nav-link:focus-visible { outline: 2px solid var(--link); outline-offset: -2px; }
.site-nav-link.active { color: var(--link); font-weight: 650; background: color-mix(in srgb, var(--link) 12%, transparent); border-inline-start: 2px solid var(--link); }
.site-nav-folder { margin-top: .35rem; }
.site-nav-folder > summary { cursor: pointer; padding: .25rem .4rem; font-weight: 600; color: var(--muted); font-size: .82rem; letter-spacing: .01em; user-select: none; }
.site-nav-children { padding-left: .75rem; border-left: 1px solid var(--border); margin-left: .5rem; }
.site-main { flex: 1; min-width: 0; padding: 2.25rem 2.5rem 4rem; }
.site-main:focus { outline: none; }
.site-article { max-width: 780px; margin: 0 auto; }
.site-article > :first-child { margin-top: 0; }
.site-backlinks { max-width: 780px; margin: 2.5rem auto 0; padding-top: 1rem; border-top: 1px solid var(--border); }
.site-backlinks h2 { font-size: .8rem; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); border: 0; padding: 0; margin: 0 0 .6rem; }
.site-backlinks ul { list-style: none; padding: 0; margin: 0; display: flex; flex-wrap: wrap; gap: .5rem 1.1rem; }
.site-backlinks li { margin: 0; }
.site-backlinks a { font-size: .9rem; }
@media (max-width: 768px) {
  .site-shell { flex-direction: column; }
  .site-nav { width: 100%; border-right: 0; border-bottom: 1px solid var(--border); max-height: 35vh; }
  .site-main { padding: 1.5rem 1.1rem 3rem; }
}
@media (prefers-contrast: more) {
  .site-search input { border-width: 2px; }
  .site-nav-link.active { outline: 1px solid var(--link); }
  .site-nav-link:focus-visible, .site-brand:focus-visible, .site-search-item:focus-visible { outline: 2px solid currentColor; outline-offset: 2px; }
}
@media (forced-colors: active) {
  .site-header, .site-nav, .site-search input, .site-search-results, .site-nav-children, .site-backlinks { border-color: CanvasText; }
  .site-nav-link.active { outline: 2px solid Highlight; outline-offset: -2px; }
  .site-search input:focus, .site-nav-link:focus-visible, .site-brand:focus-visible, .site-search-item:focus-visible { outline: 2px solid Highlight; outline-offset: 2px; }
}
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after { transition: none !important; animation: none !important; scroll-behavior: auto !important; }
}
@media print {
  .site-skip-link, .site-header, .site-nav, .site-search { display: none !important; }
  .site-main { padding: 0; }
  .site-article, .site-backlinks { max-width: none; }
}
"#;

const SITE_SEARCH_JS: &str = r#"(function () {
  var input = document.getElementById("markdev-search-input");
  var panel = document.getElementById("markdev-search-results");
  var status = document.getElementById("markdev-search-status");
  if (!input || !panel) return;
  var root = document.body.getAttribute("data-site-root") || "";
  var index = Array.isArray(window.__MARKDEV_SEARCH_INDEX__) ? window.__MARKDEV_SEARCH_INDEX__ : null;
  var loading = false;
  var options = [];
  var activeIndex = -1;

  function announce(message) {
    if (status) {
      status.textContent = message;
    }
  }

  function setActive(nextIndex) {
    for (var i = 0; i < options.length; i++) {
      options[i].setAttribute("aria-selected", "false");
    }
    if (nextIndex >= 0 && nextIndex < options.length) {
      activeIndex = nextIndex;
      var activeEl = options[activeIndex];
      activeEl.setAttribute("aria-selected", "true");
      input.setAttribute("aria-activedescendant", activeEl.id);
      if (typeof activeEl.scrollIntoView === "function") {
        activeEl.scrollIntoView({ block: "nearest" });
      }
    } else {
      activeIndex = -1;
      input.setAttribute("aria-activedescendant", "");
    }
  }

  function closePanel(clearStatus) {
    panel.hidden = true;
    input.setAttribute("aria-expanded", "false");
    setActive(-1);
    if (clearStatus) {
      announce("");
    }
  }

  function ensureIndex(cb) {
    if (index) { cb(index); return; }
    if (loading) return;
    loading = true;
    fetch(root + "search-index.json")
      .then(function (r) { return r.ok ? r.json() : []; })
      .then(function (data) { index = Array.isArray(data) ? data : []; cb(index); })
      .catch(function () { index = []; cb(index); });
  }

  function score(entry, terms) {
    var title = (entry.title || "").toLowerCase();
    var headings = Array.isArray(entry.headings) ? entry.headings.join(" ").toLowerCase() : "";
    var body = (entry.body || "").toLowerCase();
    var total = 0;
    for (var i = 0; i < terms.length; i++) {
      var t = terms[i];
      if (title.indexOf(t) !== -1) { total += 10; }
      else if (headings.indexOf(t) !== -1) { total += 5; }
      else if (body.indexOf(t) !== -1) { total += 1; }
      else { return 0; }
    }
    return total;
  }

  function renderResults(query, items) {
    while (panel.firstChild) panel.removeChild(panel.firstChild);
    options = [];
    setActive(-1);
    var trimmed = query.trim();
    if (!trimmed) { closePanel(true); return; }
    var terms = trimmed.toLowerCase().split(/\s+/).filter(Boolean);
    var scored = [];
    for (var i = 0; i < items.length; i++) {
      var s = score(items[i], terms);
      if (s > 0) scored.push({ entry: items[i], score: s });
    }
    scored.sort(function (a, b) { return b.score - a.score; });
    if (scored.length === 0) {
      var empty = document.createElement("div");
      empty.className = "site-search-empty";
      empty.textContent = "No matching notes";
      panel.appendChild(empty);
      panel.hidden = false;
      input.setAttribute("aria-expanded", "true");
      announce("No matching notes");
      return;
    }
    var limit = Math.min(scored.length, 12);
    for (var j = 0; j < limit; j++) {
      var e = scored[j].entry;
      var a = document.createElement("a");
      a.id = "markdev-search-option-" + j;
      a.className = "site-search-item";
      a.setAttribute("role", "option");
      a.setAttribute("aria-selected", "false");
      a.setAttribute("href", root + e.path);
      var tEl = document.createElement("div");
      tEl.className = "site-search-item-title";
      tEl.textContent = e.title || e.path;
      a.appendChild(tEl);
      if (e.folder) {
        var mEl = document.createElement("div");
        mEl.className = "site-search-item-meta";
        mEl.textContent = e.folder;
        a.appendChild(mEl);
      }
      if (e.excerpt) {
        var exEl = document.createElement("div");
        exEl.className = "site-search-item-excerpt";
        exEl.textContent = e.excerpt;
        a.appendChild(exEl);
      }
      resultNodes.push(a);
      panel.appendChild(a);
      options.push(a);
    }
    panel.hidden = false;
    input.setAttribute("aria-expanded", "true");
    if (scored.length === 1) {
      announce("1 matching note");
    } else if (scored.length > limit) {
      announce("Showing " + limit + " of " + scored.length + " matching notes");
    } else {
      announce(scored.length + " matching notes");
    }
  }

  input.addEventListener("input", function () {
    var q = input.value;
    if (!q.trim()) { closePanel(true); return; }
    ensureIndex(function (items) { renderResults(q, items); });
  });

  document.addEventListener("click", function (ev) {
    if (!panel.contains(ev.target) && ev.target !== input) {
      closePanel(false);
    }
  });

  input.addEventListener("keydown", function (ev) {
    if (ev.key === "ArrowDown") {
      if (!panel.hidden && options.length > 0) {
        ev.preventDefault();
        setActive((activeIndex + 1) % options.length);
      }
    } else if (ev.key === "ArrowUp") {
      if (!panel.hidden && options.length > 0) {
        ev.preventDefault();
        setActive(activeIndex <= 0 ? options.length - 1 : activeIndex - 1);
      }
    } else if (ev.key === "Enter") {
      if (!panel.hidden && activeIndex >= 0 && activeIndex < options.length) {
        ev.preventDefault();
        options[activeIndex].click();
      }
    } else if (ev.key === "Escape") {
      if (!panel.hidden) {
        ev.preventDefault();
      }
      closePanel(true);
      input.blur();
    }
  });
})();
"#;

#[cfg(test)]
mod tests {
    use super::{export_site, SiteExportOptions};
    use std::fs;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let dir = std::env::temp_dir().join(format!(
                "markdev-site-unit-{label}-{}-{nanos}",
                std::process::id()
            ));
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn export_site_rewrites_file_and_backslash_urls_and_omits_file_from_csp() {
        let scratch = TempDir::new("csp-file-gating");
        let vault = scratch.0.join("vault");
        let output = scratch.0.join("out");
        fs::create_dir_all(&vault).unwrap();
        fs::write(
            vault.join("Note.md"),
            concat!(
                "# Security\n\n",
                "[passwd](file:///etc/passwd)\n\n",
                "![passwd](file:///etc/passwd)\n\n",
                r"![tracker](</\evil.com/tracker.png>)",
                "\n\n",
                r"[unc](<\\\\evil.com/share>)",
                "\n",
            ),
        )
        .unwrap();

        let report = export_site(&vault, &output, &SiteExportOptions::default()).unwrap();
        assert_eq!(report.pages, 1);

        let html = fs::read_to_string(output.join("Note.html")).unwrap();
        assert!(!html.contains("file:///etc/passwd"), "{html}");
        assert!(!html.contains("evil.com"), "{html}");
        assert!(html.contains("img-src 'self' data:;"), "{html}");
        assert!(html.contains("media-src 'self' data:;"), "{html}");
        assert!(
            !html.contains("file:"),
            "site CSP and body must omit file: {html}"
        );
    }
}
