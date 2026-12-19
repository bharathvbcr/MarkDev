//! Canonical URL scheme classification shared by Rust HTML/site exports and
//! the native macOS editor via C FFI.
//!
//! Having one classifier prevents cross-runtime drift where the exporter
//! blocks a scheme that the editor forwards to `NSWorkspace`, or vice versa.

use crate::{ExportOptions, FileAccess};

/// Maximum UTF-8 bytes accepted by [`classify_url`].
pub const MAX_URL_BYTES: usize = 8 * 1024;

/// Canonical classification of a URL or link destination.
#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UrlPolicyClass {
    /// Unapproved, malformed, oversized, or empty URL scheme.
    Disallowed = 0,
    /// `http:` or `https:` network URL.
    ExternalHttp = 1,
    /// `mailto:` or `tel:` external handler URL.
    ExternalAction = 2,
    /// Protocol-relative `//host/...` network URL.
    ProtocolRelative = 3,
    /// In-document `#fragment` anchor.
    Fragment = 4,
    /// Scheme-less local/relative document path.
    DocumentPath = 5,
    /// Local `file:` document URL (empty or `localhost` authority only).
    FileUrl = 6,
    /// Internal `markdev-wiki:` scheme.
    InternalWiki = 7,
    /// Internal `markdev-footnote:` scheme.
    InternalFootnote = 8,
}

impl UrlPolicyClass {
    /// Whether this class is permitted in an exported HTML `<a href>` or
    /// `<img src>` attribute given `allow_remote` and `allow_file_urls`.
    pub const fn allowed_in_html(self, allow_remote: bool, allow_file_urls: bool) -> bool {
        match self {
            Self::ExternalHttp | Self::ProtocolRelative => allow_remote,
            Self::FileUrl => allow_file_urls,
            Self::ExternalAction | Self::Fragment | Self::DocumentPath => true,
            Self::InternalWiki | Self::InternalFootnote | Self::Disallowed => false,
        }
    }

    /// Whether this class is permitted in an inline HTML `<a>` anchor parsed
    /// by the native editor (`HTMLFlow`).
    pub const fn allowed_in_editor_anchor(self) -> bool {
        !matches!(self, Self::Disallowed)
    }
}

/// Unified security policy controlling link admission, media embed admission,
/// remote media withholding, and Content-Security-Policy generation across
/// single-file HTML export, fragment rendering, and static vault site export.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ExportSecurityPolicy {
    file_access: FileAccess,
    remote_media: bool,
    site_search: bool,
}

impl ExportSecurityPolicy {
    /// Constructs a security policy from explicit export controls.
    pub const fn new(file_access: FileAccess, remote_media: bool, site_search: bool) -> Self {
        Self {
            file_access,
            remote_media,
            site_search,
        }
    }

    /// Constructs a security policy from [`ExportOptions`] and whether static
    /// site search scripts are enabled.
    pub const fn from_export_options(options: &ExportOptions<'_>, site_search: bool) -> Self {
        Self::new(options.file_access, options.remote_media, site_search)
    }

    /// Whether `file:` URLs are permitted in exported HTML and CSP directives.
    ///
    /// Only [`FileAccess::Unrestricted`] permits `file:` URLs; [`FileAccess::Vault`]
    /// and [`FileAccess::None`] refuse them to prevent local-file leakage.
    pub const fn allows_file_urls(self) -> bool {
        matches!(self.file_access, FileAccess::Unrestricted)
    }

    /// Whether remote `http:`/`https:` and protocol-relative media embeds are permitted.
    pub const fn allows_remote_media(self) -> bool {
        self.remote_media
    }

    /// Whether a classified URL is permitted in an exported `<a href>` link.
    ///
    /// Navigating a link requires an explicit user click, so `remote_media`
    /// does not restrict external HTTP links; `file:` links remain gated by
    /// [`Self::allows_file_urls`].
    pub const fn allows_link_class(self, class: UrlPolicyClass) -> bool {
        match class {
            UrlPolicyClass::ExternalHttp
            | UrlPolicyClass::ProtocolRelative
            | UrlPolicyClass::ExternalAction
            | UrlPolicyClass::Fragment
            | UrlPolicyClass::DocumentPath => true,
            UrlPolicyClass::FileUrl => self.allows_file_urls(),
            UrlPolicyClass::InternalWiki
            | UrlPolicyClass::InternalFootnote
            | UrlPolicyClass::Disallowed => false,
        }
    }

    /// Whether a classified URL is permitted in an exported media embed
    /// (`<img>`, `<audio>`, `<video>`, or embedded PDF).
    pub const fn allows_embed_class(self, class: UrlPolicyClass) -> bool {
        match class {
            UrlPolicyClass::ExternalHttp | UrlPolicyClass::ProtocolRelative => self.remote_media,
            UrlPolicyClass::ExternalAction
            | UrlPolicyClass::Fragment
            | UrlPolicyClass::DocumentPath => true,
            UrlPolicyClass::FileUrl => self.allows_file_urls(),
            UrlPolicyClass::InternalWiki
            | UrlPolicyClass::InternalFootnote
            | UrlPolicyClass::Disallowed => false,
        }
    }

    /// Whether `destination` is permitted in an exported `<a href>` link.
    pub fn allows_link(self, destination: &str) -> bool {
        self.allows_link_class(classify_url(destination))
    }

    /// Whether `destination` is permitted in an exported media embed.
    pub fn allows_embed(self, destination: &str) -> bool {
        self.allows_embed_class(classify_url(destination))
    }

    /// Whether `destination` is a network address (`http(s):` or protocol-relative `//host`).
    pub fn is_remote(destination: &str) -> bool {
        matches!(
            classify_url(destination),
            UrlPolicyClass::ExternalHttp | UrlPolicyClass::ProtocolRelative
        )
    }

    /// Whether `destination` is a remote media address withheld because
    /// `remote_media` is disabled.
    pub fn should_withhold_embed(self, destination: &str) -> bool {
        !self.remote_media && Self::is_remote(destination)
    }

    /// Builds the Content-Security-Policy header value matching this policy.
    ///
    /// Single-file HTML exports always pass `site_search = false` and stay strictly
    /// script-free. When `site_search` is enabled for a vault website, scripts are
    /// restricted to `'self'` (never `'unsafe-inline'` or remote script origins).
    /// `file:` is included in `img-src` and `media-src` only under
    /// [`FileAccess::Unrestricted`].
    pub fn build_csp(self) -> String {
        let media_sources = match (self.allows_file_urls(), self.remote_media) {
            (true, true) => "'self' data: file: https: http:",
            (true, false) => "'self' data: file:",
            (false, true) => "'self' data: https: http:",
            (false, false) => "'self' data:",
        };
        let script_directives = if self.site_search {
            " script-src 'self'; connect-src 'self';"
        } else {
            ""
        };
        format!(
            "default-src 'none';{script_directives} img-src {media_sources}; media-src {media_sources}; style-src 'unsafe-inline'; font-src data:; object-src 'none'; base-uri 'none'; form-action 'none'"
        )
    }
}

/// Classifies `destination` under the canonical MarkDev URL scheme policy.
///
/// Strips ASCII control characters and ASCII whitespace before reading the
/// scheme, matching browser URL parsing so obfuscations such as
/// `" \tjava\nscript:alert(1)"` are classified as [`UrlPolicyClass::Disallowed`].
/// Leading backslash network-path references (`\\`, `/\`, `\/`) are rejected
/// as [`UrlPolicyClass::Disallowed`] because browsers normalize backslashes to
/// slashes in special schemes under the WHATWG URL Standard.
pub fn classify_url(destination: &str) -> UrlPolicyClass {
    if destination.len() > MAX_URL_BYTES || destination.contains('\0') {
        return UrlPolicyClass::Disallowed;
    }

    let lower = compact_lower(destination);
    if lower.is_empty() {
        return UrlPolicyClass::Disallowed;
    }

    if lower.starts_with('#') {
        return UrlPolicyClass::Fragment;
    }

    if has_backslash_network_prefix(&lower) {
        return UrlPolicyClass::Disallowed;
    }

    if lower.starts_with("//") {
        return UrlPolicyClass::ProtocolRelative;
    }

    match scheme_of(&lower) {
        None => UrlPolicyClass::DocumentPath,
        Some("http" | "https") => UrlPolicyClass::ExternalHttp,
        Some("mailto" | "tel") => UrlPolicyClass::ExternalAction,
        Some("file") => {
            if has_local_file_authority(&lower) {
                UrlPolicyClass::FileUrl
            } else {
                UrlPolicyClass::Disallowed
            }
        }
        Some("markdev-wiki") => UrlPolicyClass::InternalWiki,
        Some("markdev-footnote") => UrlPolicyClass::InternalFootnote,
        Some(_) => UrlPolicyClass::Disallowed,
    }
}

/// Whether `s` begins with a backslash network-path prefix (`\\`, `/\`, or `\/`)
/// that browsers normalize into a protocol-relative `//host` URL.
pub(crate) fn has_backslash_network_prefix(s: &str) -> bool {
    s.starts_with("\\\\") || s.starts_with("/\\") || s.starts_with("\\/")
}

/// `destination` lowercased, without the ASCII controls and whitespace a
/// browser drops from a URL before reading its scheme.
pub(crate) fn compact_lower(destination: &str) -> String {
    destination
        .chars()
        .filter(|character| !character.is_ascii_control() && !character.is_ascii_whitespace())
        .collect::<String>()
        .to_ascii_lowercase()
}

/// The scheme of a [`compact_lower`]ed destination: what precedes the first
/// `:`, when that comes before any `/`, `?` or `#`. A `\` does not end it:
/// `\javascript:x` names an unknown scheme rather than a relative path, and
/// backslash network paths are refused before the scheme is read.
pub(crate) fn scheme_of(lower: &str) -> Option<&str> {
    lower.find(':').and_then(|colon| {
        let boundary = lower.find(['/', '?', '#']).unwrap_or(usize::MAX);
        (colon < boundary).then_some(&lower[..colon])
    })
}

/// Ensures a `file:` URL has either no authority, an empty authority
/// (`file:///path`), or `localhost` (`file://localhost/path`). Remote SMB/UNC
/// authorities such as `file://attacker.invalid/share` or backslash-separated
/// authorities (`file://attacker.invalid\share`, `file:\\attacker.invalid\share`,
/// `file:/\attacker.invalid/share`, `file:\/attacker.invalid/share`) are rejected.
fn has_local_file_authority(lower: &str) -> bool {
    let Some(rest) = lower.strip_prefix("file:") else {
        return false;
    };
    if has_backslash_network_prefix(rest) || rest.starts_with('\\') {
        return false;
    }
    match rest.strip_prefix("//") {
        Some(authority_and_path) => {
            let host_end = authority_and_path
                .find(['/', '\\', '?', '#'])
                .unwrap_or(authority_and_path.len());
            let host = &authority_and_path[..host_end];
            host.is_empty() || host == "localhost"
        }
        None => !rest.is_empty() && !rest.starts_with('\\'),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn permits_allowlisted_schemes_and_document_paths() {
        assert_eq!(
            classify_url("https://example.com/a"),
            UrlPolicyClass::ExternalHttp
        );
        assert_eq!(
            classify_url("HTTP://EXAMPLE.COM"),
            UrlPolicyClass::ExternalHttp
        );
        assert_eq!(
            classify_url("mailto:user@example.com"),
            UrlPolicyClass::ExternalAction
        );
        assert_eq!(
            classify_url("tel:+1-555-0100"),
            UrlPolicyClass::ExternalAction
        );
        assert_eq!(
            classify_url("//example.com/path"),
            UrlPolicyClass::ProtocolRelative
        );
        assert_eq!(classify_url("#heading"), UrlPolicyClass::Fragment);
        assert_eq!(classify_url("./notes/a.md"), UrlPolicyClass::DocumentPath);
        assert_eq!(
            classify_url("Guide.md%23Heading"),
            UrlPolicyClass::DocumentPath
        );
        assert_eq!(
            classify_url("dir/file:with:colon.md"),
            UrlPolicyClass::DocumentPath
        );
        assert_eq!(
            classify_url("file:///tmp/vault/Note.md"),
            UrlPolicyClass::FileUrl
        );
        assert_eq!(
            classify_url("file://localhost/tmp/Note.md"),
            UrlPolicyClass::FileUrl
        );
        assert_eq!(
            classify_url("markdev-wiki://Note"),
            UrlPolicyClass::InternalWiki
        );
        assert_eq!(
            classify_url("markdev-footnote://ref"),
            UrlPolicyClass::InternalFootnote
        );
    }

    #[test]
    fn rejects_unapproved_and_obfuscated_schemes() {
        for bad in [
            "",
            "   ",
            "javascript:alert(1)",
            "JaVaScRiPt:alert(1)",
            " \tjava\nscript:alert(1)",
            "vbscript:msgbox(1)",
            "data:text/html,<script>alert(1)</script>",
            "blob:https://example.com/id",
            "ssh://evil.example",
            "smb://evil.example/share",
            "ftp://example.com/file",
            "foo:bar",
            "file://evil.example/share/x.md",
            r"file:\\evil.example\share\x.md",
            r"file:/\evil.example/share/x.md",
            r"file:\/evil.example/share/x.md",
            r"file://evil.example\share\x.md",
            r"file:\evil.example\share\x.md",
            r"\\evil.com/x",
            r"/\evil.com/x",
            r"\/evil.com/x",
            " \t/\\\nevil.com/x",
            " \t\\/\nevil.com/x",
            " \t\\\\\nevil.com/x",
            "file://evil.example\\share\\x.md",
            "file:\\\\evil.example\\share\\x.md",
            "file:/\\evil.example/share/x.md",
            "file:\\/evil.example/share/x.md",
            "file:\\evil.example/x.md",
            "\\\\evil.com/x",
            "/\\evil.com/x",
            "\\/evil.com/x",
            " \t/\\evil.com/tracker.png",
            "https://example.com/\0bad",
        ] {
            assert_eq!(
                classify_url(bad),
                UrlPolicyClass::Disallowed,
                "input: {bad:?}"
            );
        }
    }

    #[test]
    fn allowed_in_html_gates_file_urls_and_remote_urls() {
        assert!(!UrlPolicyClass::FileUrl.allowed_in_html(false, false));
        assert!(!UrlPolicyClass::FileUrl.allowed_in_html(true, false));
        assert!(UrlPolicyClass::FileUrl.allowed_in_html(false, true));
        assert!(UrlPolicyClass::FileUrl.allowed_in_html(true, true));

        assert!(!UrlPolicyClass::ExternalHttp.allowed_in_html(false, true));
        assert!(UrlPolicyClass::ExternalHttp.allowed_in_html(true, false));
        assert!(!UrlPolicyClass::ProtocolRelative.allowed_in_html(false, true));
        assert!(UrlPolicyClass::ProtocolRelative.allowed_in_html(true, false));

        assert!(UrlPolicyClass::DocumentPath.allowed_in_html(false, false));
        assert!(UrlPolicyClass::Fragment.allowed_in_html(false, false));
        assert!(UrlPolicyClass::ExternalAction.allowed_in_html(false, false));
        assert!(!UrlPolicyClass::Disallowed.allowed_in_html(true, true));
    }

    #[test]
    fn rejects_oversized_url() {
        let huge = format!("https://example.com/{}", "a".repeat(MAX_URL_BYTES));
        assert_eq!(classify_url(&huge), UrlPolicyClass::Disallowed);
    }

    #[test]
    fn a_backslash_before_the_colon_does_not_turn_a_scheme_into_a_path() {
        // What precedes the first `:` is still a scheme when a `\` comes
        // first. Origin/main refused these, and the exported-HTML property
        // test reads `href="%5Cjavascript:"` as an unknown scheme.
        for destination in [
            r"\javascript:alert(1)",
            r"\JaVaScRiPt:alert(1)",
            r" \tjava\script:alert(1)",
            r"\data:text/html,x",
            r"dir\sub:x",
        ] {
            assert_eq!(
                classify_url(destination),
                UrlPolicyClass::Disallowed,
                "{destination:?}"
            );
        }
        // Backslash-separated `file:` authorities are still read as hosts.
        assert_eq!(
            classify_url(r"file://evil.example\share\x.md"),
            UrlPolicyClass::Disallowed
        );
        assert_eq!(
            classify_url("file://localhost/tmp/a.md"),
            UrlPolicyClass::FileUrl
        );
        assert_eq!(classify_url(r"notes\a.md"), UrlPolicyClass::DocumentPath);
    }

    #[test]
    fn export_security_policy_enforces_file_access_remote_media_and_csp() {
        let unrestricted_local = ExportSecurityPolicy::new(FileAccess::Unrestricted, false, false);
        assert!(unrestricted_local.allows_file_urls());
        assert!(unrestricted_local.allows_link("file:///tmp/a.md"));
        assert!(unrestricted_local.allows_embed("file:///tmp/a.png"));
        assert!(unrestricted_local.allows_link("https://example.com"));
        assert!(!unrestricted_local.allows_embed("https://example.com/a.png"));
        assert!(unrestricted_local.should_withhold_embed("https://example.com/a.png"));
        assert!(!unrestricted_local.should_withhold_embed("/\\evil.com/a.png"));
        assert!(!unrestricted_local.allows_link("/\\evil.com/x"));
        assert!(!unrestricted_local.allows_embed("\\\\evil.com/x"));
        let csp = unrestricted_local.build_csp();
        assert!(csp.contains("img-src 'self' data: file:;"));
        assert!(csp.contains("media-src 'self' data: file:;"));
        assert!(!csp.contains("https:"));
        assert!(!csp.contains("script-src"));

        let unrestricted_remote = ExportSecurityPolicy::new(FileAccess::Unrestricted, true, false);
        assert!(unrestricted_remote.allows_embed("https://example.com/a.png"));
        assert!(!unrestricted_remote.should_withhold_embed("https://example.com/a.png"));
        let csp = unrestricted_remote.build_csp();
        assert!(csp.contains("img-src 'self' data: file: https: http:;"));
        assert!(csp.contains("media-src 'self' data: file: https: http:;"));

        for confined in [FileAccess::Vault, FileAccess::None] {
            let local = ExportSecurityPolicy::new(confined, false, false);
            assert!(!local.allows_file_urls());
            assert!(!local.allows_link("file:///etc/passwd"));
            assert!(!local.allows_embed("file:///etc/passwd"));
            assert!(!local.allows_link("file://localhost/etc/passwd"));
            assert!(!local.allows_embed("file://localhost/etc/passwd"));
            assert!(local.allows_link("./note.md"));
            assert!(local.allows_embed("./pic.png"));
            let csp = local.build_csp();
            assert!(csp.contains("img-src 'self' data:;"));
            assert!(csp.contains("media-src 'self' data:;"));
            assert!(!csp.contains("file:"));

            let remote_search = ExportSecurityPolicy::new(confined, true, true);
            assert!(!remote_search.allows_link("file:///etc/passwd"));
            assert!(remote_search.allows_embed("https://example.com/a.png"));
            let csp = remote_search.build_csp();
            assert!(csp.contains("script-src 'self'; connect-src 'self';"));
            assert!(csp.contains("img-src 'self' data: https: http:;"));
            assert!(csp.contains("media-src 'self' data: https: http:;"));
            assert!(!csp.contains("file:"));
        }
    }
}
