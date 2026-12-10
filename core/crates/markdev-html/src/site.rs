//! A whole vault exported as a linked static site.
//!
//! Every note becomes a page at the same relative path with an `.html`
//! extension, rendered exactly as **Export as HTML…** renders one note, and
//! links between notes point at each other's pages. An optional
//! `markdev.site.toml` manifest at the vault root configures the publishing
//! origin, metadata defaults, root `index.md` handling, `robots.txt` policy,
//! and optional `llms-full.txt` output. Pictures are embedded in each page;
//! audio, video and PDFs are linked where they live in the vault.

use std::collections::{BTreeMap, VecDeque};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::{
    encode_path_component, extract_frontmatter_metadata, is_valid_http_url,
    render_document_with_metadata, strip_frontmatter, DocumentMetadata, ExportOptions, FileAccess,
    LinkBase, SiteLayout, MAX_SOURCE_BYTES,
};

/// Most notes one site export renders.
pub const MAX_SITE_NOTES: usize = 20_000;
/// Most directory entries one site export examines while collecting notes.
const MAX_SITE_SCAN_ENTRIES: usize = 200_000;
/// Maximum byte size of `markdev.site.toml`.
const MAX_MANIFEST_BYTES: usize = 64 * 1024;
/// Hard output ceiling for `llms-full.txt` so large vaults cannot exhaust memory or disk.
pub const MAX_LLMS_FULL_BYTES: usize = 8 * 1_048_576;

/// How the site's root `index.html` is produced when the vault contains a root `index.md`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum IndexStrategy {
    /// Keep an authored root `index.md` at `index.html` and write the generated
    /// directory listing to `directory.html`. If no root `index.md` exists, the
    /// directory listing is written to `index.html`.
    #[default]
    PreserveRoot,
    /// Always write the generated directory listing to `index.html`.
    Directory,
}

/// Policy written to `robots.txt`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RobotsPolicy {
    /// Allow crawlers (`User-agent: *\nAllow: /`) and advertise `sitemap.xml` when `site_url` is set.
    #[default]
    Allow,
    /// Disallow crawlers (`User-agent: *\nDisallow: /`).
    Disallow,
}

/// Publishing options passed programmatically or via `md_site_export_with_config`.
///
/// Any `Some(...)` field overrides the corresponding value in `markdev.site.toml`;
/// `None` falls back to `markdev.site.toml` and then to defaults.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SiteExportConfig {
    pub site_url: Option<String>,
    pub title: Option<String>,
    pub description: Option<String>,
    pub index_strategy: Option<IndexStrategy>,
    pub robots_policy: Option<RobotsPolicy>,
    pub emit_llms_full: Option<bool>,
    /// Optional cap for `llms-full.txt` bytes, clamped to [`MAX_LLMS_FULL_BYTES`].
    pub max_llms_full_bytes: Option<usize>,
}

/// Resolved publishing settings after merging defaults, `markdev.site.toml`, and `SiteExportConfig`.
#[derive(Clone, Debug)]
struct ResolvedSiteConfig {
    site_url: Option<String>,
    title: String,
    description: Option<String>,
    index_strategy: IndexStrategy,
    robots_policy: RobotsPolicy,
    emit_llms_full: bool,
    max_llms_full_bytes: usize,
}

/// What a site export did.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct SiteReport {
    /// Pages written, not counting the generated directory index.
    pub pages: usize,
    /// Vault-relative paths of notes that were not exported, with why.
    pub skipped: Vec<String>,
    /// The site's front page.
    pub index: PathBuf,
    /// Path to `directory.html` when an authored root `index.md` was preserved.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub directory: Option<PathBuf>,
    /// Crawler and discovery files written (e.g. `robots.txt`, `sitemap.xml`, `llms.txt`).
    pub crawler_files: Vec<String>,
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
    /// `markdev.site.toml` or `SiteExportConfig` contained invalid settings.
    InvalidConfig(String),
}

struct ExportedPage {
    relative_html: PathBuf,
    title: String,
    description: Option<String>,
    canonical: Option<String>,
    noindex: bool,
    is_root_index: bool,
}

/// Renders every note under `vault_root` into `output_root`.
///
/// Reads optional `markdev.site.toml` from `vault_root` when present.
/// `output_root` is created if needed. It may sit inside the vault (its own
/// pages are then skipped when collecting notes) but must not be the vault.
pub fn export_site(vault_root: &Path, output_root: &Path) -> Result<SiteReport, SiteExportError> {
    export_site_with_config(vault_root, output_root, &SiteExportConfig::default())
}

/// Renders every note under `vault_root` into `output_root` with explicit publishing options.
///
/// Any field set in `config` overrides `markdev.site.toml` at `vault_root`.
pub fn export_site_with_config(
    vault_root: &Path,
    output_root: &Path,
    config: &SiteExportConfig,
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

    let manifest = load_vault_manifest(&vault)?;
    let resolved = resolve_config(&vault, &manifest, config)?;

    let (notes, truncated) = collect_notes(&vault, &output);
    let mut report = SiteReport {
        truncated,
        ..SiteReport::default()
    };
    let mut exported: Vec<ExportedPage> = Vec::new();
    let mut llms_full_buffer = if resolved.emit_llms_full {
        Some(LlmsFullBuilder::new(
            &resolved.title,
            resolved.description.as_deref(),
            resolved.max_llms_full_bytes,
        ))
    } else {
        None
    };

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

        let is_root_index = is_root_index_note(&relative);
        let relative_html = if is_root_index {
            PathBuf::from("index.html")
        } else {
            relative.with_extension("html")
        };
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
        let computed_canonical = page_url(resolved.site_url.as_deref(), &relative_html);
        let fallback_meta = DocumentMetadata {
            title: None,
            description: resolved.description.clone(),
            canonical: computed_canonical
                .as_deref()
                .filter(|u| is_valid_http_url(u))
                .map(str::to_owned),
            og_image: None,
            noindex: false,
        };
        let effective_meta = frontmatter.with_fallback(&fallback_meta);
        let effective_title = effective_meta
            .title
            .clone()
            .unwrap_or_else(|| stem_title.clone());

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
        let html =
            match render_document_with_metadata(&source, &stem_title, &options, &fallback_meta) {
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
        report.pages += 1;

        let url_for_crawler = effective_meta
            .canonical
            .clone()
            .or_else(|| page_url(resolved.site_url.as_deref(), &relative_html));

        if !effective_meta.noindex {
            if let Some(builder) = llms_full_buffer.as_mut() {
                let body = strip_frontmatter(&source);
                builder.push_note(
                    &effective_title,
                    url_for_crawler.as_deref().unwrap_or(&display),
                    body,
                );
            }
        }

        exported.push(ExportedPage {
            relative_html,
            title: effective_title,
            description: effective_meta.description,
            canonical: effective_meta.canonical,
            noindex: effective_meta.noindex,
            is_root_index,
        });
    }

    let has_preserved_root = resolved.index_strategy == IndexStrategy::PreserveRoot
        && exported.iter().any(|p| p.is_root_index);
    let listing_pages: Vec<(PathBuf, String)> = exported
        .iter()
        .map(|p| (p.relative_html.clone(), p.title.clone()))
        .collect();

    let (index_path, directory_path, listing_rel) = if has_preserved_root {
        (
            output.join("index.html"),
            Some(output.join("directory.html")),
            PathBuf::from("directory.html"),
        )
    } else {
        (output.join("index.html"), None, PathBuf::from("index.html"))
    };

    let listing_title = if has_preserved_root {
        format!("{} — Directory", resolved.title)
    } else {
        resolved.title.clone()
    };
    let listing_fallback = DocumentMetadata {
        title: None,
        description: resolved.description.clone(),
        canonical: page_url(resolved.site_url.as_deref(), &listing_rel)
            .filter(|u| is_valid_http_url(u)),
        og_image: None,
        noindex: false,
    };
    let listing_html = render_document_with_metadata(
        &index_markdown(&resolved.title, &listing_pages),
        &listing_title,
        &ExportOptions::default(),
        &listing_fallback,
    )
    .map_err(|e| SiteExportError::OutputUnwritable(format!("{e:?}")))?;

    let listing_target = directory_path.as_ref().unwrap_or(&index_path);
    write_atomically(listing_target, listing_html.as_bytes())
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;

    report.index = index_path;
    report.directory = directory_path;

    // Generate crawler and discovery files atomically.
    let robots = build_robots_txt(&resolved);
    write_atomically(&output.join("robots.txt"), robots.as_bytes())
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
    report.crawler_files.push("robots.txt".to_owned());

    let sitemap = build_sitemap_xml(&resolved, &exported, &listing_rel);
    write_atomically(&output.join("sitemap.xml"), sitemap.as_bytes())
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
    report.crawler_files.push("sitemap.xml".to_owned());

    let llms = build_llms_txt(&resolved, &exported);
    write_atomically(&output.join("llms.txt"), llms.as_bytes())
        .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
    report.crawler_files.push("llms.txt".to_owned());

    if let Some(builder) = llms_full_buffer {
        let llms_full = builder.finish();
        write_atomically(&output.join("llms-full.txt"), llms_full.as_bytes())
            .map_err(|e| SiteExportError::OutputUnwritable(e.to_string()))?;
        report.crawler_files.push("llms-full.txt".to_owned());
    }

    Ok(report)
}

fn is_root_index_note(relative: &Path) -> bool {
    let is_root = relative
        .parent()
        .is_none_or(|parent| parent.as_os_str().is_empty());
    is_root
        && relative
            .file_stem()
            .is_some_and(|stem| stem.to_string_lossy().eq_ignore_ascii_case("index"))
}

/// Loads `markdev.site.toml` from `vault`, confined strictly inside `vault`.
fn load_vault_manifest(vault: &Path) -> Result<SiteExportConfig, SiteExportError> {
    let manifest_path = vault.join("markdev.site.toml");
    match fs::symlink_metadata(&manifest_path) {
        Ok(_) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(SiteExportConfig::default());
        }
        Err(err) => {
            return Err(SiteExportError::InvalidConfig(format!(
                "could not inspect markdev.site.toml: {err}"
            )));
        }
    }

    let canonical = fs::canonicalize(&manifest_path).map_err(|_| {
        SiteExportError::InvalidConfig("markdev.site.toml could not be resolved".to_owned())
    })?;
    if !canonical.starts_with(vault) || !canonical.is_file() {
        return Err(SiteExportError::InvalidConfig(
            "markdev.site.toml must be a regular file inside the vault".to_owned(),
        ));
    }

    let file = fs::File::open(&canonical).map_err(|err| {
        SiteExportError::InvalidConfig(format!("could not read markdev.site.toml: {err}"))
    })?;
    let mut bytes = Vec::new();
    file.take(MAX_MANIFEST_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|err| {
            SiteExportError::InvalidConfig(format!("could not read markdev.site.toml: {err}"))
        })?;
    if bytes.len() > MAX_MANIFEST_BYTES {
        return Err(SiteExportError::InvalidConfig(format!(
            "markdev.site.toml exceeds the {MAX_MANIFEST_BYTES}-byte limit"
        )));
    }
    let text = String::from_utf8(bytes).map_err(|_| {
        SiteExportError::InvalidConfig("markdev.site.toml must be valid UTF-8".to_owned())
    })?;
    parse_manifest_toml(&text)
}

/// Parses the flat `markdev.site.toml` schema without external dependencies.
fn parse_manifest_toml(text: &str) -> Result<SiteExportConfig, SiteExportError> {
    let mut config = SiteExportConfig::default();
    for (line_idx, raw_line) in text.lines().enumerate() {
        let line_no = line_idx + 1;
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((raw_key, raw_value)) = line.split_once('=') else {
            return Err(SiteExportError::InvalidConfig(format!(
                "markdev.site.toml:{line_no}: expected `key = value`"
            )));
        };
        let key = raw_key.trim();
        let value = raw_value.trim();
        match key {
            "site_url" => {
                let parsed = parse_toml_string(value, line_no)?;
                config.site_url = Some(parsed);
            }
            "title" => {
                let parsed = parse_toml_string(value, line_no)?;
                config.title = Some(parsed);
            }
            "description" => {
                let parsed = parse_toml_string(value, line_no)?;
                config.description = Some(parsed);
            }
            "index_strategy" => {
                let parsed = parse_toml_string(value, line_no)?;
                config.index_strategy = Some(match parsed.as_str() {
                    "preserve_root" => IndexStrategy::PreserveRoot,
                    "directory" => IndexStrategy::Directory,
                    other => {
                        return Err(SiteExportError::InvalidConfig(format!(
                            "markdev.site.toml:{line_no}: invalid index_strategy `{other}` (expected `preserve_root` or `directory`)"
                        )));
                    }
                });
            }
            "robots_policy" => {
                let parsed = parse_toml_string(value, line_no)?;
                config.robots_policy = Some(match parsed.as_str() {
                    "allow" => RobotsPolicy::Allow,
                    "disallow" => RobotsPolicy::Disallow,
                    other => {
                        return Err(SiteExportError::InvalidConfig(format!(
                            "markdev.site.toml:{line_no}: invalid robots_policy `{other}` (expected `allow` or `disallow`)"
                        )));
                    }
                });
            }
            "emit_llms_full" => {
                let parsed = parse_toml_bool(value, line_no)?;
                config.emit_llms_full = Some(parsed);
            }
            other => {
                return Err(SiteExportError::InvalidConfig(format!(
                    "markdev.site.toml:{line_no}: unknown key `{other}`"
                )));
            }
        }
    }
    Ok(config)
}

fn parse_toml_string(raw: &str, line_no: usize) -> Result<String, SiteExportError> {
    if let Some(rest) = raw.strip_prefix('"') {
        let mut out = String::with_capacity(rest.len());
        let mut chars = rest.chars();
        while let Some(ch) = chars.next() {
            match ch {
                '"' => {
                    let trailing = chars.as_str().trim();
                    if trailing.is_empty() || trailing.starts_with('#') {
                        return Ok(out);
                    }
                    return Err(SiteExportError::InvalidConfig(format!(
                        "markdev.site.toml:{line_no}: unexpected trailing characters after string"
                    )));
                }
                '\\' => {
                    let Some(escaped) = chars.next() else {
                        return Err(SiteExportError::InvalidConfig(format!(
                            "markdev.site.toml:{line_no}: unterminated escape sequence"
                        )));
                    };
                    match escaped {
                        '"' => out.push('"'),
                        '\\' => out.push('\\'),
                        'n' => out.push('\n'),
                        'r' => out.push('\r'),
                        't' => out.push('\t'),
                        other => {
                            return Err(SiteExportError::InvalidConfig(format!(
                                "markdev.site.toml:{line_no}: unsupported escape `\\{other}`"
                            )));
                        }
                    }
                }
                other => out.push(other),
            }
        }
        Err(SiteExportError::InvalidConfig(format!(
            "markdev.site.toml:{line_no}: unterminated string"
        )))
    } else if let Some(rest) = raw.strip_prefix('\'') {
        if let Some(end) = rest.find('\'') {
            let trailing = rest[end + 1..].trim();
            if trailing.is_empty() || trailing.starts_with('#') {
                return Ok(rest[..end].to_owned());
            }
            return Err(SiteExportError::InvalidConfig(format!(
                "markdev.site.toml:{line_no}: unexpected trailing characters after literal string"
            )));
        }
        Err(SiteExportError::InvalidConfig(format!(
            "markdev.site.toml:{line_no}: unterminated literal string"
        )))
    } else {
        Err(SiteExportError::InvalidConfig(format!(
            "markdev.site.toml:{line_no}: expected a quoted string value"
        )))
    }
}

fn parse_toml_bool(raw: &str, line_no: usize) -> Result<bool, SiteExportError> {
    let token = raw.split('#').next().unwrap_or("").trim();
    match token {
        "true" => Ok(true),
        "false" => Ok(false),
        other => Err(SiteExportError::InvalidConfig(format!(
            "markdev.site.toml:{line_no}: expected boolean (`true` or `false`), got `{other}`"
        ))),
    }
}

fn resolve_config(
    vault: &Path,
    manifest: &SiteExportConfig,
    overrides: &SiteExportConfig,
) -> Result<ResolvedSiteConfig, SiteExportError> {
    let raw_site_url = overrides
        .site_url
        .as_deref()
        .or(manifest.site_url.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let site_url = match raw_site_url {
        Some(url) => {
            if !is_valid_http_url(url) {
                return Err(SiteExportError::InvalidConfig(format!(
                    "site_url must be a valid http:// or https:// URL: `{url}`"
                )));
            }
            Some(url.trim_end_matches('/').to_owned())
        }
        None => None,
    };

    let default_title = vault
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "Vault".to_owned());
    let title = overrides
        .title
        .as_deref()
        .or(manifest.title.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or(default_title);

    let description = overrides
        .description
        .as_deref()
        .or(manifest.description.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    let index_strategy = overrides
        .index_strategy
        .or(manifest.index_strategy)
        .unwrap_or_default();
    let robots_policy = overrides
        .robots_policy
        .or(manifest.robots_policy)
        .unwrap_or_default();
    let emit_llms_full = overrides
        .emit_llms_full
        .or(manifest.emit_llms_full)
        .unwrap_or(false);
    let max_llms_full_bytes = overrides
        .max_llms_full_bytes
        .or(manifest.max_llms_full_bytes)
        .unwrap_or(MAX_LLMS_FULL_BYTES)
        .min(MAX_LLMS_FULL_BYTES);

    Ok(ResolvedSiteConfig {
        site_url,
        title,
        description,
        index_strategy,
        robots_policy,
        emit_llms_full,
        max_llms_full_bytes,
    })
}

fn encode_relative_url_path(relative: &Path) -> String {
    relative
        .components()
        .map(|c| encode_path_component(&c.as_os_str().to_string_lossy()))
        .collect::<Vec<_>>()
        .join("/")
}

fn page_url(site_url: Option<&str>, relative_html: &Path) -> Option<String> {
    let encoded = encode_relative_url_path(relative_html);
    let is_root_index = encoded == "index.html";
    match site_url {
        Some(base) => {
            if is_root_index {
                Some(format!("{base}/"))
            } else {
                Some(format!("{base}/{encoded}"))
            }
        }
        None => {
            if is_root_index {
                Some("/".to_owned())
            } else {
                Some(format!("/{encoded}"))
            }
        }
    }
}

fn build_robots_txt(config: &ResolvedSiteConfig) -> String {
    match config.robots_policy {
        RobotsPolicy::Allow => {
            let mut out = String::from("User-agent: *\nAllow: /\n");
            if let Some(site_url) = &config.site_url {
                out.push_str(&format!("\nSitemap: {site_url}/sitemap.xml\n"));
            }
            out
        }
        RobotsPolicy::Disallow => String::from("User-agent: *\nDisallow: /\n"),
    }
}

fn xml_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            other => out.push(other),
        }
    }
    out
}

fn build_sitemap_xml(
    config: &ResolvedSiteConfig,
    pages: &[ExportedPage],
    listing_rel: &Path,
) -> String {
    let mut out = String::from(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
         <urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n",
    );
    let mut seen_listing = false;
    for page in pages {
        if page.noindex {
            continue;
        }
        if page.relative_html == listing_rel {
            seen_listing = true;
        }
        let loc = page
            .canonical
            .clone()
            .or_else(|| page_url(config.site_url.as_deref(), &page.relative_html))
            .unwrap_or_default();
        out.push_str("  <url>\n    <loc>");
        out.push_str(&xml_escape(&loc));
        out.push_str("</loc>\n  </url>\n");
    }
    if !seen_listing {
        if let Some(loc) = page_url(config.site_url.as_deref(), listing_rel) {
            out.push_str("  <url>\n    <loc>");
            out.push_str(&xml_escape(&loc));
            out.push_str("</loc>\n  </url>\n");
        }
    }
    out.push_str("</urlset>\n");
    out
}

fn build_llms_txt(config: &ResolvedSiteConfig, pages: &[ExportedPage]) -> String {
    let mut out = format!("# {}\n", config.title);
    if let Some(description) = &config.description {
        out.push_str(&format!("\n> {description}\n"));
    }
    out.push_str("\n## Pages\n\n");
    for page in pages {
        if page.noindex {
            continue;
        }
        let loc = page
            .canonical
            .clone()
            .or_else(|| page_url(config.site_url.as_deref(), &page.relative_html))
            .unwrap_or_default();
        if let Some(desc) = page.description.as_deref().filter(|d| !d.is_empty()) {
            out.push_str(&format!(
                "- [{}]({}): {}\n",
                escape_markdown(&page.title),
                loc,
                desc.replace(['\r', '\n'], " ")
            ));
        } else {
            out.push_str(&format!("- [{}]({})\n", escape_markdown(&page.title), loc));
        }
    }
    out
}

struct LlmsFullBuilder {
    content: String,
    budget: usize,
    truncated: bool,
}

impl LlmsFullBuilder {
    const TRUNCATION_NOTICE: &'static str =
        "\n<!-- Truncated: llms-full.txt size budget reached -->\n";

    fn new(title: &str, description: Option<&str>, budget: usize) -> Self {
        let mut header = format!("# {title}\n");
        if let Some(desc) = description {
            header.push_str(&format!("\n> {desc}\n"));
        }
        let mut content = String::new();
        let mut truncated = false;
        if header.len() <= budget {
            content.push_str(&header);
        } else {
            let cut = floor_char_boundary(&header, budget);
            content.push_str(&header[..cut]);
            truncated = true;
        }
        Self {
            content,
            budget,
            truncated,
        }
    }

    fn push_note(&mut self, title: &str, url: &str, body: &str) {
        if self.truncated {
            return;
        }
        let section = format!("\n---\n\n## {title}\nSource: {url}\n\n{}\n", body.trim());
        let reserve = Self::TRUNCATION_NOTICE.len();
        if self.content.len().saturating_add(section.len()) <= self.budget {
            self.content.push_str(&section);
        } else {
            self.truncated = true;
            if self.content.len().saturating_add(reserve) <= self.budget {
                self.content.push_str(Self::TRUNCATION_NOTICE);
            }
        }
    }

    fn finish(self) -> String {
        self.content
    }
}

fn floor_char_boundary(s: &str, max_bytes: usize) -> usize {
    if max_bytes >= s.len() {
        return s.len();
    }
    let mut idx = max_bytes;
    while idx > 0 && !s.is_char_boundary(idx) {
        idx -= 1;
    }
    idx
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
fn index_markdown(title: &str, pages: &[(PathBuf, String)]) -> String {
    let mut folders: BTreeMap<String, Vec<(String, String)>> = BTreeMap::new();
    for (relative, name) in pages {
        let folder = relative
            .parent()
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or_default();
        let href = encode_relative_url_path(relative);
        folders
            .entry(folder)
            .or_default()
            .push((escape_markdown(name), href));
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
