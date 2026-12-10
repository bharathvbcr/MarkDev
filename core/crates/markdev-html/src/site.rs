//! A whole vault exported as a linked static site.
//!
//! Every note becomes a page at the same relative path with an `.html`
//! extension, rendered exactly as **Export as HTML…** renders one note, and
//! links between notes point at each other's pages. An `index.html` at the
//! site root lists every page by folder. Pictures are embedded in each page;
//! audio, video and PDFs are linked where they live in the vault.

use std::collections::{BTreeMap, VecDeque};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::{
    encode_path_component, extract_frontmatter_metadata, render_document_with_metadata,
    validate_base_url, ExportOptions, FileAccess, LinkBase, PageMetadata, SiteLayout,
    MAX_SOURCE_BYTES,
};

/// Most notes one site export renders.
pub const MAX_SITE_NOTES: usize = 20_000;
/// Most directory entries one site export examines while collecting notes.
const MAX_SITE_SCAN_ENTRIES: usize = 200_000;

/// Optional publishing settings for [`export_site_with_options`].
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SiteExportOptions<'a> {
    /// Absolute `http://` or `https://` base URL where the exported site will
    /// be hosted (for example `https://notes.example.com` or
    /// `https://example.com/docs`). When valid, pages receive absolute
    /// `<link rel="canonical">` and `og:url` metadata and `sitemap.xml` is
    /// emitted alongside `robots.txt` and `llms.txt`.
    pub base_url: Option<&'a str>,
}

/// What a site export did.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct SiteReport {
    /// Pages written, not counting the index.
    pub pages: usize,
    /// Vault-relative paths of notes that were not exported, with why.
    pub skipped: Vec<String>,
    /// The site's front page.
    pub index: PathBuf,
    /// Whether the vault had more notes than [`MAX_SITE_NOTES`].
    pub truncated: bool,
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

struct ExportedPage {
    relative: PathBuf,
    title: String,
    description: Option<String>,
}

/// Renders every note under `vault_root` into `output_root`.
///
/// `output_root` is created if needed. It may sit inside the vault (its own
/// pages are then skipped when collecting notes) but must not be the vault.
pub fn export_site(vault_root: &Path, output_root: &Path) -> Result<SiteReport, SiteExportError> {
    export_site_with_options(vault_root, output_root, &SiteExportOptions::default())
}

/// Renders every note under `vault_root` into `output_root` with explicit
/// publishing options.
pub fn export_site_with_options(
    vault_root: &Path,
    output_root: &Path,
    site_options: &SiteExportOptions<'_>,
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

    let (notes, truncated) = collect_notes(&vault, &output);
    let root_index_meta = find_root_index_metadata(&vault, &notes);
    let base_url = match site_options.base_url {
        Some(explicit) => validate_base_url(explicit),
        None => root_index_meta
            .as_ref()
            .and_then(|meta| meta.site_url.as_deref().or(meta.base_url.as_deref()))
            .and_then(validate_base_url),
    };

    let mut report = SiteReport {
        truncated,
        ..SiteReport::default()
    };
    let mut written: Vec<ExportedPage> = Vec::new();
    let mut has_root_index = false;
    let root_index_path = output.join("index.html");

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
        let Some(folder) = page.parent() else {
            continue;
        };
        if let Err(error) = fs::create_dir_all(folder) {
            report.skipped.push(format!("{display}: {error}"));
            continue;
        }
        let stem_title = note
            .file_stem()
            .map(|stem| stem.to_string_lossy().into_owned())
            .unwrap_or_else(|| display.clone());
        let frontmatter = extract_frontmatter_metadata(&source);
        let page_title = frontmatter.title.unwrap_or_else(|| stem_title.clone());
        let is_root_index = page == root_index_path;
        let derived_canonical = base_url
            .as_deref()
            .map(|base| page_url(base, &relative_html));
        let page_meta = PageMetadata {
            canonical_url: derived_canonical.as_deref(),
            og_type: if is_root_index { "website" } else { "article" },
        };
        let options = ExportOptions {
            asset_base: note.parent(),
            vault_root: Some(&vault),
            link_base: LinkBase::Directory(folder),
            site: Some(SiteLayout {
                vault_root: &vault,
                output_root: &output,
            }),
            file_access: FileAccess::Vault,
            remote_media: false,
            max_embedded_bytes: None,
        };
        let html = match render_document_with_metadata(&source, &stem_title, &options, &page_meta) {
            Ok(html) => html,
            Err(error) => {
                report.skipped.push(format!("{display}: {error:?}"));
                continue;
            }
        };
        if let Err(error) = write_atomically(&page, html.as_bytes()) {
            report.skipped.push(format!("{display}: {error}"));
            continue;
        }
        if is_root_index {
            has_root_index = true;
        }
        report.pages += 1;
        written.push(ExportedPage {
            relative: relative_html,
            title: page_title,
            description: frontmatter.description,
        });
    }

    let site_title = root_index_meta
        .as_ref()
        .and_then(|meta| meta.title.clone())
        .or_else(|| {
            vault
                .file_name()
                .map(|name| name.to_string_lossy().into_owned())
        })
        .unwrap_or_else(|| "Vault".to_owned());
    let site_description = root_index_meta
        .as_ref()
        .and_then(|meta| meta.description.clone());

    let listing_relative = if has_root_index {
        PathBuf::from("directory.html")
    } else {
        PathBuf::from("index.html")
    };
    let listing_path = output.join(&listing_relative);
    let listing_canonical = base_url
        .as_deref()
        .map(|base| page_url(base, &listing_relative));
    let listing_meta = PageMetadata {
        canonical_url: listing_canonical.as_deref(),
        og_type: "website",
    };
    let listing_html = render_document_with_metadata(
        &index_markdown(&site_title, &written),
        &site_title,
        &ExportOptions::default(),
        &listing_meta,
    )
    .map_err(|e| SiteExportError::OutputUnwritable(format!("{e:?}")))?;
    write_atomically(&listing_path, listing_html.as_bytes())
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;

    let robots = render_robots_txt(base_url.as_deref());
    write_atomically(&output.join("robots.txt"), robots.as_bytes())
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;

    let llms = render_llms_txt(
        &site_title,
        site_description.as_deref(),
        &written,
        has_root_index,
        base_url.as_deref(),
    );
    write_atomically(&output.join("llms.txt"), llms.as_bytes())
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;

    if let Some(base) = base_url.as_deref() {
        let sitemap = render_sitemap_xml(base, &written, has_root_index);
        write_atomically(&output.join("sitemap.xml"), sitemap.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
    }

    report.index = root_index_path;
    Ok(report)
}

fn find_root_index_metadata(vault: &Path, notes: &[PathBuf]) -> Option<crate::FrontmatterMetadata> {
    let root_note = notes.iter().find(|note| {
        note.strip_prefix(vault)
            .ok()
            .is_some_and(|rel| rel.with_extension("html") == Path::new("index.html"))
    })?;
    let source = read_note(root_note)?;
    Some(extract_frontmatter_metadata(&source))
}

fn encoded_relative_href(relative: &Path) -> String {
    relative
        .components()
        .map(|c| encode_path_component(&c.as_os_str().to_string_lossy()))
        .collect::<Vec<_>>()
        .join("/")
}

fn page_url(base_url: &str, relative_html: &Path) -> String {
    if relative_html == Path::new("index.html") {
        format!("{base_url}/")
    } else {
        format!("{base_url}/{}", encoded_relative_href(relative_html))
    }
}

fn render_robots_txt(base_url: Option<&str>) -> String {
    let mut out = String::from("User-agent: *\nAllow: /\n");
    if let Some(base) = base_url {
        out.push_str(&format!("\nSitemap: {base}/sitemap.xml\n"));
    }
    out
}

fn render_llms_txt(
    site_title: &str,
    site_description: Option<&str>,
    pages: &[ExportedPage],
    has_root_index: bool,
    base_url: Option<&str>,
) -> String {
    let mut out = format!("# {site_title}\n");
    if let Some(desc) = site_description {
        out.push_str(&format!("\n> {desc}\n"));
    }
    out.push_str("\n## Pages\n\n");
    for page in pages {
        let destination = match base_url {
            Some(base) => page_url(base, &page.relative),
            None => encoded_relative_href(&page.relative),
        };
        match page.description.as_deref() {
            Some(desc) => out.push_str(&format!("- [{}]({destination}): {desc}\n", page.title)),
            None => out.push_str(&format!("- [{}]({destination})\n", page.title)),
        }
    }
    if has_root_index {
        let dir_rel = Path::new("directory.html");
        let destination = match base_url {
            Some(base) => page_url(base, dir_rel),
            None => encoded_relative_href(dir_rel),
        };
        out.push_str(&format!(
            "- [Directory]({destination}): Complete index of vault pages\n"
        ));
    }
    out
}

fn render_sitemap_xml(base_url: &str, pages: &[ExportedPage], has_root_index: bool) -> String {
    let mut out = String::from(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
         <urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n",
    );
    if !has_root_index {
        let root_loc = escape_xml(&format!("{base_url}/"));
        out.push_str(&format!("  <url><loc>{root_loc}</loc></url>\n"));
    }
    for page in pages {
        let loc = escape_xml(&page_url(base_url, &page.relative));
        out.push_str(&format!("  <url><loc>{loc}</loc></url>\n"));
    }
    if has_root_index {
        let dir_loc = escape_xml(&page_url(base_url, Path::new("directory.html")));
        out.push_str(&format!("  <url><loc>{dir_loc}</loc></url>\n"));
    }
    out.push_str("</urlset>\n");
    out
}

fn escape_xml(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for character in text.chars() {
        match character {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(character),
        }
    }
    out
}

/// Every Markdown note in the vault, sorted, skipping hidden folders,
/// `node_modules`, and the site folder itself.
fn collect_notes(vault: &Path, output: &Path) -> (Vec<PathBuf>, bool) {
    let mut notes = Vec::new();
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
                return (notes, true);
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
                        return (notes, true);
                    }
                    notes.push(path);
                }
            }
        }
    }
    notes.sort();
    (notes, false)
}

fn read_note(path: &Path) -> Option<String> {
    let file = fs::File::open(path).ok()?;
    let length = file.metadata().ok()?.len();
    if length > MAX_SOURCE_BYTES as u64 {
        return None;
    }
    let mut bytes = Vec::with_capacity(length as usize);
    file.take(MAX_SOURCE_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() > MAX_SOURCE_BYTES {
        return None;
    }
    String::from_utf8(bytes).ok()
}

/// Writes beside the destination and renames over it, so a failed export
/// never leaves a half-written page behind.
fn write_atomically(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let temporary = path.with_file_name(format!(".{name}.{}.tmp", std::process::id()));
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
fn index_markdown(title: &str, pages: &[ExportedPage]) -> String {
    let mut folders: BTreeMap<String, Vec<(String, String)>> = BTreeMap::new();
    for page in pages {
        let folder = page
            .relative
            .parent()
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or_default();
        let href = encoded_relative_href(&page.relative);
        folders
            .entry(folder)
            .or_default()
            .push((escape_markdown(&page.title), href));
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
