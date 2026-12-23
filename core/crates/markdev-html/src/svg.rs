//! Allowlist-based, bounded SVG XML sanitizer.
//!
//! Used by both the Rust HTML/site exporter (when embedding SVGs into
//! `data:image/svg+xml` URIs and generating CSP-protected site wrapper pages)
//! and the macOS editor/Quick Look preview over C FFI.
//!
//! # Guarantees
//! - Byte, element, attribute, and nesting-depth bounds are enforced before
//!   allocating unbounded XML structures.
//! - Only UTF-8 (with optional BOM) and UTF-16LE/BE are decoded; UTF-32,
//!   malformed sequences, and embedded NULs are rejected.
//! - DTDs (`<!DOCTYPE ...>`), entity declarations, custom entity references,
//!   processing instructions, comments, active/non-allowlisted elements
//!   (`<script>`, `<style>`, `<foreignObject>`, `<animate*>`, `<iframe>`, etc.),
//!   `on*` event handlers, inline `style` attributes, `xml:base`/`base`, and
//!   non-fragment external URLs (`href`, `xlink:href`, `src`, `url(...)`) are
//!   stripped.
//! - Output is canonical UTF-8 XML (`<?xml version="1.0" encoding="UTF-8"?>`
//!   followed by the sanitized `<svg ...>...</svg>` tree) with all attribute
//!   values and text content cleanly XML-escaped.

use std::borrow::Cow;
use std::collections::HashSet;

/// Maximum raw SVG byte length accepted by [`sanitize_svg`].
pub const MAX_SVG_BYTES: usize = 1_048_576;
/// Maximum total XML elements inspected during SVG sanitization.
pub const MAX_SVG_ELEMENTS: usize = 16_384;
/// Maximum total XML attributes inspected during SVG sanitization.
pub const MAX_SVG_ATTRIBUTES: usize = 65_536;
/// Maximum XML element nesting depth allowed during SVG sanitization.
pub const MAX_SVG_DEPTH: usize = 128;

/// Most attributes on one element compared pairwise for duplicates. Real
/// elements stay under this; past it a hash set keeps a hostile element with
/// [`MAX_SVG_ATTRIBUTES`] attributes from costing their square.
const MAX_PAIRWISE_ATTRIBUTES: usize = 24;

const SVG_NAMESPACE: &str = "http://www.w3.org/2000/svg";
const XLINK_NAMESPACE: &str = "http://www.w3.org/1999/xlink";
const XML_DECLARATION: &str = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>";

/// Sanitized, self-contained UTF-8 SVG output.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SanitizedSvg {
    /// Canonical clean UTF-8 SVG bytes ready for rendering or base64 embedding.
    pub bytes: Vec<u8>,
    /// `true` if any active, external, or disallowed construct (DTD, entity,
    /// processing instruction, active element, `on*` handler, inline `style`,
    /// `xml:base`/`base`, external URL, `@import`, etc.) was stripped.
    pub stripped_unsafe: bool,
}

/// Why an SVG buffer was refused outright rather than sanitized.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SvgError {
    TooLarge,
    UnsupportedEncoding,
    MalformedXml,
    NotSvgRoot,
    TooManyElements,
    TooManyAttributes,
    TooDeep,
    OutputTooLarge,
    /// Disallowed element, attribute, entity, comment, PI, or active scheme
    /// encountered under [`SvgSanitizeProfile::StrictInlineDiagram`].
    UnsafeContent,
}

/// Sanitization profile controlling the allowlist and failure semantics.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SvgSanitizeProfile {
    /// Standalone SVG sanitization for `data:image/svg+xml` embedding and FFI:
    /// emits `<?xml ...?>`, permits gradients/filters/same-document `#id` refs,
    /// and strips unsafe constructs while reporting `stripped_unsafe`.
    Standard,
    /// Strict inline-diagram profile for Mermaid SVG output embedded directly
    /// into HTML: restricts elements to static geometry and text primitives,
    /// disallows `href`/`xlink:href`/`src`/`style`/`url(...)`, comments,
    /// processing instructions, CDATA, DOCTYPE, and active schemes, omits the
    /// `<?xml ...?>` declaration, and fails closed with [`SvgError::UnsafeContent`]
    /// if any disallowed construct is encountered.
    StrictInlineDiagram,
}

/// Sanitizes `bytes` under the default [`MAX_SVG_BYTES`] ceiling.
pub fn sanitize_svg(bytes: &[u8]) -> Result<SanitizedSvg, SvgError> {
    sanitize_svg_checked(bytes, MAX_SVG_BYTES)
}

/// Sanitizes `bytes`, enforcing `max_bytes.min(MAX_SVG_BYTES)` before any
/// decoding or XML allocation occurs.
pub fn sanitize_svg_checked(bytes: &[u8], max_bytes: usize) -> Result<SanitizedSvg, SvgError> {
    sanitize_svg_with_profile(bytes, max_bytes, SvgSanitizeProfile::Standard)
}

/// Sanitizes `bytes` under the requested [`SvgSanitizeProfile`], enforcing
/// `max_bytes.min(MAX_SVG_BYTES)` before any decoding or XML allocation occurs.
pub fn sanitize_svg_with_profile(
    bytes: &[u8],
    max_bytes: usize,
    profile: SvgSanitizeProfile,
) -> Result<SanitizedSvg, SvgError> {
    let effective_max = max_bytes.min(MAX_SVG_BYTES);
    if bytes.is_empty() || bytes.len() > effective_max {
        return Err(if bytes.is_empty() {
            SvgError::MalformedXml
        } else {
            SvgError::TooLarge
        });
    }

    let text = decode_xml(bytes)?;
    if text.contains('\0') {
        return Err(SvgError::MalformedXml);
    }

    let max_output = match profile {
        SvgSanitizeProfile::Standard => effective_max.saturating_mul(2).max(4096),
        SvgSanitizeProfile::StrictInlineDiagram => effective_max,
    };
    let mut sanitizer = Sanitizer::new(&text, max_output, profile);
    let result = sanitizer.run()?;
    if profile == SvgSanitizeProfile::StrictInlineDiagram && result.stripped_unsafe {
        return Err(SvgError::UnsafeContent);
    }
    Ok(result)
}

/// Decodes UTF-8 (with optional BOM) or UTF-16LE/BE, rejecting UTF-32 and
/// invalid sequences.
fn decode_xml(bytes: &[u8]) -> Result<Cow<'_, str>, SvgError> {
    // Reject UTF-32 BOMs and leading UTF-32 `<`.
    if bytes.starts_with(&[0x00, 0x00, 0xFE, 0xFF])
        || bytes.starts_with(&[0xFF, 0xFE, 0x00, 0x00])
        || bytes.starts_with(&[0x00, 0x00, 0x00, 0x3C])
        || bytes.starts_with(&[0x3C, 0x00, 0x00, 0x00])
    {
        return Err(SvgError::UnsupportedEncoding);
    }

    if let Some(rest) = bytes.strip_prefix(&[0xFF, 0xFE]) {
        return decode_utf16(rest, true).map(Cow::Owned);
    }
    if let Some(rest) = bytes.strip_prefix(&[0xFE, 0xFF]) {
        return decode_utf16(rest, false).map(Cow::Owned);
    }
    if bytes.starts_with(&[0x3C, 0x00]) {
        return decode_utf16(bytes, true).map(Cow::Owned);
    }
    if bytes.starts_with(&[0x00, 0x3C]) {
        return decode_utf16(bytes, false).map(Cow::Owned);
    }

    let utf8_bytes = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(bytes);
    std::str::from_utf8(utf8_bytes)
        .map(Cow::Borrowed)
        .map_err(|_| SvgError::UnsupportedEncoding)
}

fn decode_utf16(bytes: &[u8], little_endian: bool) -> Result<String, SvgError> {
    if !bytes.len().is_multiple_of(2) {
        return Err(SvgError::UnsupportedEncoding);
    }
    let mut units = Vec::with_capacity(bytes.len() / 2);
    let (pairs, _) = bytes.as_chunks::<2>();
    for pair in pairs {
        let unit = if little_endian {
            u16::from_le_bytes(*pair)
        } else {
            u16::from_be_bytes(*pair)
        };
        units.push(unit);
    }
    String::from_utf16(&units).map_err(|_| SvgError::UnsupportedEncoding)
}

#[derive(Clone, Debug)]
struct OpenElement<'a> {
    /// Original qualified name from input (used to match closing tag).
    raw_name: &'a str,
    /// Canonical emitted local name, or `None` if this element was stripped.
    emitted_name: Option<&'static str>,
    /// Whether direct text children may be emitted inside this element.
    allows_text: bool,
}

struct Sanitizer<'a> {
    src: &'a str,
    pos: usize,
    out: String,
    max_output: usize,
    profile: SvgSanitizeProfile,
    elements: usize,
    attributes: usize,
    stack: Vec<OpenElement<'a>>,
    saw_root: bool,
    stripped_unsafe: bool,
}

impl<'a> Sanitizer<'a> {
    fn new(src: &'a str, max_output: usize, profile: SvgSanitizeProfile) -> Self {
        let extra = match profile {
            SvgSanitizeProfile::Standard => XML_DECLARATION.len(),
            SvgSanitizeProfile::StrictInlineDiagram => 0,
        };
        let mut out = String::with_capacity(src.len().min(max_output).saturating_add(extra));
        if profile == SvgSanitizeProfile::Standard {
            out.push_str(XML_DECLARATION);
        }
        Self {
            src,
            pos: 0,
            out,
            max_output,
            profile,
            elements: 0,
            attributes: 0,
            stack: Vec::new(),
            saw_root: false,
            stripped_unsafe: false,
        }
    }

    fn is_strict_diagram(&self) -> bool {
        self.profile == SvgSanitizeProfile::StrictInlineDiagram
    }

    fn remaining(&self) -> &'a str {
        &self.src[self.pos..]
    }

    fn skip_ws(&mut self) {
        let bytes = self.src.as_bytes();
        while bytes
            .get(self.pos)
            .is_some_and(|&byte| is_xml_ws(char::from(byte)))
        {
            self.pos += 1;
        }
    }

    fn push_out(&mut self, s: &str) -> Result<(), SvgError> {
        if self.out.len().saturating_add(s.len()) > self.max_output {
            return Err(SvgError::OutputTooLarge);
        }
        self.out.push_str(s);
        Ok(())
    }

    fn push_char(&mut self, ch: char) -> Result<(), SvgError> {
        if self.out.len().saturating_add(ch.len_utf8()) > self.max_output {
            return Err(SvgError::OutputTooLarge);
        }
        self.out.push(ch);
        Ok(())
    }

    fn run(&mut self) -> Result<SanitizedSvg, SvgError> {
        // Parse prolog: optional XML declaration, comments, PIs, DOCTYPE.
        self.parse_prolog()?;

        // Must begin with the root `<svg>` element.
        if !self.remaining().starts_with('<')
            || self.remaining().starts_with("</")
            || self.remaining().starts_with("<!")
            || self.remaining().starts_with("<?")
        {
            return Err(SvgError::NotSvgRoot);
        }

        // Main XML node loop while root is open (or parsing root itself).
        while self.pos < self.src.len() {
            if self.saw_root && self.stack.is_empty() {
                break;
            }
            if self.remaining().starts_with("<!--") {
                self.skip_comment()?;
            } else if self.remaining().starts_with("<![CDATA[") {
                self.handle_cdata()?;
            } else if self.remaining().starts_with("<?") {
                self.skip_pi(false)?;
            } else if self.remaining().starts_with("<!") {
                // Any `<!DOCTYPE` or `<!ENTITY` inside the body is malformed.
                return Err(SvgError::MalformedXml);
            } else if self.remaining().starts_with("</") {
                self.handle_end_tag()?;
            } else if self.remaining().starts_with('<') {
                self.handle_start_tag()?;
            } else {
                self.handle_text()?;
            }
        }

        if !self.saw_root || !self.stack.is_empty() {
            return Err(SvgError::MalformedXml);
        }

        // Epilog: allow only trailing whitespace, comments, or stripped PIs.
        loop {
            self.skip_ws();
            if self.pos >= self.src.len() {
                break;
            }
            if self.remaining().starts_with("<!--") {
                self.skip_comment()?;
            } else if self.remaining().starts_with("<?") {
                self.skip_pi(false)?;
            } else {
                return Err(SvgError::MalformedXml);
            }
        }

        Ok(SanitizedSvg {
            bytes: std::mem::take(&mut self.out).into_bytes(),
            stripped_unsafe: self.stripped_unsafe,
        })
    }

    fn parse_prolog(&mut self) -> Result<(), SvgError> {
        let mut saw_xml_decl = false;
        let mut saw_doctype = false;
        loop {
            self.skip_ws();
            if self.remaining().starts_with("<!--") {
                self.skip_comment()?;
            } else if self.remaining().starts_with("<?") {
                let is_xml_decl = self.skip_pi(!saw_xml_decl)?;
                if is_xml_decl {
                    saw_xml_decl = true;
                }
            } else if starts_with_ignore_ascii_case(self.remaining(), "<!doctype") {
                if saw_doctype {
                    return Err(SvgError::MalformedXml);
                }
                saw_doctype = true;
                self.skip_doctype()?;
                self.stripped_unsafe = true;
            } else {
                break;
            }
        }
        Ok(())
    }

    fn skip_comment(&mut self) -> Result<(), SvgError> {
        debug_assert!(self.remaining().starts_with("<!--"));
        self.pos += 4;
        let Some(end) = self.remaining().find("-->") else {
            return Err(SvgError::MalformedXml);
        };
        // XML forbids `--` inside comment body.
        if self.remaining()[..end].contains("--") {
            return Err(SvgError::MalformedXml);
        }
        self.pos += end + 3;
        if self.is_strict_diagram() {
            self.stripped_unsafe = true;
        }
        Ok(())
    }

    /// Skips `<?target ...?>`. Returns `true` if it was a valid prolog `<?xml ...?>`
    /// declaration (which does not set `stripped_unsafe` under [`SvgSanitizeProfile::Standard`]).
    fn skip_pi(&mut self, allow_xml_decl: bool) -> Result<bool, SvgError> {
        debug_assert!(self.remaining().starts_with("<?"));
        self.pos += 2;
        let Some(end) = self.remaining().find("?>") else {
            return Err(SvgError::MalformedXml);
        };
        let body = &self.remaining()[..end];
        let target_end = body.find(|c: char| is_xml_ws(c)).unwrap_or(body.len());
        let target = &body[..target_end];
        if target.is_empty() || !is_xml_name(target) {
            return Err(SvgError::MalformedXml);
        }
        self.pos += end + 2;

        if !self.is_strict_diagram() && allow_xml_decl && target == "xml" {
            Ok(true)
        } else {
            self.stripped_unsafe = true;
            Ok(false)
        }
    }

    /// Skips `<!DOCTYPE ...>` including optional `[ ... ]` internal subsets
    /// while respecting quoted strings and nested `<!...>` declarations.
    fn skip_doctype(&mut self) -> Result<(), SvgError> {
        self.pos += "<!doctype".len();
        let mut quote: Option<u8> = None;
        let mut bracket_depth: usize = 0;
        let bytes = self.src.as_bytes();
        while self.pos < bytes.len() {
            let b = bytes[self.pos];
            self.pos += 1;
            if let Some(q) = quote {
                if b == q {
                    quote = None;
                }
                continue;
            }
            match b {
                b'"' | b'\'' => quote = Some(b),
                b'[' => bracket_depth += 1,
                b']' => {
                    if bracket_depth == 0 {
                        return Err(SvgError::MalformedXml);
                    }
                    bracket_depth -= 1;
                }
                b'>' if bracket_depth == 0 => return Ok(()),
                _ => {}
            }
        }
        Err(SvgError::MalformedXml)
    }

    fn handle_cdata(&mut self) -> Result<(), SvgError> {
        debug_assert!(self.remaining().starts_with("<![CDATA["));
        if self.stack.is_empty() {
            return Err(SvgError::MalformedXml);
        }
        self.pos += 9;
        let Some(end) = self.remaining().find("]]>") else {
            return Err(SvgError::MalformedXml);
        };
        let content = &self.remaining()[..end];
        self.pos += end + 3;

        if self.is_strict_diagram() || contains_css_import(content) {
            self.stripped_unsafe = true;
            return Ok(());
        }
        if self.should_emit_text() {
            self.emit_escaped_text(content)?;
        }
        Ok(())
    }

    fn handle_text(&mut self) -> Result<(), SvgError> {
        let end = self.remaining().find('<').unwrap_or(self.remaining().len());
        let raw = &self.remaining()[..end];
        self.pos += end;

        let (decoded, had_disallowed_entity) = decode_entities(raw);
        if had_disallowed_entity {
            self.stripped_unsafe = true;
        }
        if contains_css_import(&decoded) {
            self.stripped_unsafe = true;
            return Ok(());
        }
        if self.should_emit_text() {
            self.emit_escaped_text(&decoded)?;
        }
        Ok(())
    }

    fn should_emit_text(&self) -> bool {
        self.stack
            .last()
            .is_some_and(|top| top.emitted_name.is_some() && top.allows_text)
    }

    fn in_skipped_subtree(&self) -> bool {
        self.stack.iter().any(|el| el.emitted_name.is_none())
    }

    fn handle_start_tag(&mut self) -> Result<(), SvgError> {
        debug_assert!(self.remaining().starts_with('<'));
        self.pos += 1;

        let raw_name = self.read_name()?;
        if raw_name.is_empty() {
            return Err(SvgError::MalformedXml);
        }

        // Enforce element and depth limits before doing further work.
        self.elements += 1;
        if self.elements > MAX_SVG_ELEMENTS {
            return Err(SvgError::TooManyElements);
        }
        let new_depth = self.stack.len() + 1;
        if new_depth > MAX_SVG_DEPTH {
            return Err(SvgError::TooDeep);
        }

        // Parse attributes.
        let mut attrs: Vec<(&'a str, &'a str)> = Vec::new();
        let mut seen_attr_names: HashSet<&'a str> = HashSet::new();
        let mut self_closing = false;

        loop {
            let ws_before = self.pos;
            self.skip_ws();
            if self.remaining().starts_with("/>") {
                self.pos += 2;
                self_closing = true;
                break;
            }
            if self.remaining().starts_with('>') {
                self.pos += 1;
                break;
            }
            if self.pos == ws_before {
                return Err(SvgError::MalformedXml);
            }
            let attr_name = self.read_name()?;
            if attr_name.is_empty() {
                return Err(SvgError::MalformedXml);
            }
            self.skip_ws();
            if !self.remaining().starts_with('=') {
                return Err(SvgError::MalformedXml);
            }
            self.pos += 1;
            self.skip_ws();
            let raw_value = self.read_quoted_value()?;

            self.attributes += 1;
            if self.attributes > MAX_SVG_ATTRIBUTES {
                return Err(SvgError::TooManyAttributes);
            }
            let duplicate = if attrs.len() < MAX_PAIRWISE_ATTRIBUTES {
                attrs.iter().any(|(name, _)| *name == attr_name)
            } else {
                if seen_attr_names.is_empty() {
                    seen_attr_names.extend(attrs.iter().map(|(name, _)| *name));
                }
                !seen_attr_names.insert(attr_name)
            };
            if duplicate {
                return Err(SvgError::MalformedXml);
            }
            attrs.push((attr_name, raw_value));
        }

        let is_root = !self.saw_root;
        let local_name = local_part(raw_name);
        let prefix = prefix_part(raw_name);

        if is_root {
            if !local_name.eq_ignore_ascii_case("svg") {
                return Err(SvgError::NotSvgRoot);
            }
            // If the root declares a non-SVG namespace, mark it unsafe and
            // normalize to the canonical SVG namespace on output.
            for (k, v) in &attrs {
                if declares_namespace_of(k, prefix) {
                    let (decoded, _) = decode_entities(v);
                    if decoded.trim() != SVG_NAMESPACE {
                        self.stripped_unsafe = true;
                    }
                }
            }
            self.saw_root = true;
        }

        // Determine if this element is emitted or stripped.
        let parent_skipped = self.in_skipped_subtree();
        let mut foreign_ns = false;
        if !is_root {
            // Check if this child element declares a non-SVG namespace for itself.
            for (k, v) in &attrs {
                if declares_namespace_of(k, prefix) {
                    let (decoded, _) = decode_entities(v);
                    let namespace = decoded.trim();
                    // `xmlns=""` only undeclares the default namespace.
                    let undeclared = prefix.is_none() && namespace.is_empty();
                    if !undeclared && namespace != SVG_NAMESPACE {
                        foreign_ns = true;
                    }
                }
            }
        }

        let strict = self.is_strict_diagram();
        let canonical_tag = if parent_skipped || foreign_ns || (strict && prefix.is_some()) {
            None
        } else if strict {
            strict_inline_diagram_element(local_name)
        } else {
            allowlisted_element(local_name)
        };

        if canonical_tag.is_none() {
            if !parent_skipped {
                self.stripped_unsafe = true;
            }
            if !self_closing {
                self.stack.push(OpenElement {
                    raw_name,
                    emitted_name: None,
                    allows_text: false,
                });
            }
            return Ok(());
        }

        let tag = canonical_tag.expect("checked Some above");
        let mut emitted_attrs: Vec<(Cow<'static, str>, Cow<'a, str>)> =
            Vec::with_capacity(attrs.len());
        let mut has_svg_xmlns = false;
        let mut needs_xlink_xmlns = false;

        for (raw_attr_name, raw_attr_value) in attrs {
            let (decoded_val, had_bad_entity) = decode_entities(raw_attr_value);
            if had_bad_entity {
                self.stripped_unsafe = true;
            }
            let trimmed = decoded_val.trim();

            if raw_attr_name == "xmlns" {
                if is_root && trimmed == SVG_NAMESPACE {
                    has_svg_xmlns = true;
                } else if strict {
                    self.stripped_unsafe = true;
                }
                continue;
            }
            if raw_attr_name.starts_with("xmlns:") {
                if strict {
                    self.stripped_unsafe = true;
                    continue;
                }
                if trimmed == XLINK_NAMESPACE && raw_attr_name == "xmlns:xlink" {
                    // Emitted automatically on root if xlink:href is used, or preserved on root.
                    continue;
                }
                if trimmed == SVG_NAMESPACE {
                    continue;
                }
                // Strip foreign namespace declarations.
                continue;
            }

            let attr_local = local_part(raw_attr_name);
            let attr_local_lower = ascii_lowercase(attr_local);

            if attr_local_lower.starts_with("on") {
                self.stripped_unsafe = true;
                continue;
            }
            if attr_local_lower == "base" {
                if strict || !trimmed.is_empty() {
                    self.stripped_unsafe = true;
                }
                continue;
            }
            if attr_local_lower == "style" {
                if strict || !trimmed.is_empty() {
                    self.stripped_unsafe = true;
                }
                continue;
            }
            if attr_local_lower == "href" || attr_local_lower == "src" {
                if strict {
                    self.stripped_unsafe = true;
                    continue;
                }
                if trimmed.is_empty() {
                    continue;
                }
                if !is_safe_fragment_ref(trimmed) {
                    self.stripped_unsafe = true;
                    continue;
                }
                if raw_attr_name.eq_ignore_ascii_case("xlink:href") {
                    needs_xlink_xmlns = true;
                    emitted_attrs.push(("xlink:href".into(), trimmed.to_owned().into()));
                } else if attr_local_lower == "href" {
                    emitted_attrs.push(("href".into(), trimmed.to_owned().into()));
                } else {
                    self.stripped_unsafe = true;
                }
                continue;
            }

            if strict {
                if has_unterminated_entity(raw_attr_value)
                    || !strict_diagram_attr_value_is_safe(&decoded_val)
                {
                    self.stripped_unsafe = true;
                    continue;
                }
                if let Some(canonical_attr) = strict_inline_diagram_attribute(raw_attr_name) {
                    emitted_attrs.push((canonical_attr.into(), decoded_val));
                } else {
                    self.stripped_unsafe = true;
                }
                continue;
            }

            // Check any `url(...)` inside attribute value (e.g. `fill`, `clip-path`, `filter`, `mask`).
            if contains_ignore_ascii_case(&decoded_val, "url(") && !fragment_urls_only(&decoded_val)
            {
                self.stripped_unsafe = true;
                continue;
            }
            if contains_css_import(&decoded_val) {
                self.stripped_unsafe = true;
                continue;
            }

            // Preserve allowlisted attributes.
            if let Some(canonical_attr) = allowlisted_attribute(raw_attr_name) {
                emitted_attrs.push((canonical_attr, decoded_val));
            }
        }

        // Emit start tag.
        self.push_char('<')?;
        self.push_out(tag)?;
        if is_root {
            let _ = has_svg_xmlns;
            self.push_out(" xmlns=\"")?;
            self.push_out(SVG_NAMESPACE)?;
            self.push_char('"')?;
            if needs_xlink_xmlns {
                self.push_out(" xmlns:xlink=\"")?;
                self.push_out(XLINK_NAMESPACE)?;
                self.push_char('"')?;
            }
        } else if needs_xlink_xmlns {
            self.push_out(" xmlns:xlink=\"")?;
            self.push_out(XLINK_NAMESPACE)?;
            self.push_char('"')?;
        }

        for (name, value) in emitted_attrs {
            self.push_char(' ')?;
            self.push_out(&name)?;
            self.push_out("=\"")?;
            self.emit_escaped_attr(&value)?;
            self.push_char('"')?;
        }

        if self_closing {
            self.push_out("/>")?;
        } else {
            self.push_char('>')?;
            self.stack.push(OpenElement {
                raw_name,
                emitted_name: Some(tag),
                allows_text: allows_text_children(tag),
            });
        }
        Ok(())
    }

    fn handle_end_tag(&mut self) -> Result<(), SvgError> {
        debug_assert!(self.remaining().starts_with("</"));
        self.pos += 2;
        let raw_name = self.read_name()?;
        self.skip_ws();
        if !self.remaining().starts_with('>') {
            return Err(SvgError::MalformedXml);
        }
        self.pos += 1;

        let Some(open) = self.stack.pop() else {
            return Err(SvgError::MalformedXml);
        };
        if open.raw_name != raw_name {
            return Err(SvgError::MalformedXml);
        }
        if let Some(tag) = open.emitted_name {
            self.push_out("</")?;
            self.push_out(tag)?;
            self.push_char('>')?;
        }
        Ok(())
    }

    fn read_name(&mut self) -> Result<&'a str, SvgError> {
        let start = self.pos;
        for (idx, ch) in self.remaining().char_indices() {
            let valid = if idx == 0 {
                is_xml_name_start(ch)
            } else {
                is_xml_name_char(ch)
            };
            if !valid {
                let name = &self.src[start..start + idx];
                self.pos = start + idx;
                return Ok(name);
            }
        }
        let name = &self.src[start..];
        self.pos = self.src.len();
        Ok(name)
    }

    fn read_quoted_value(&mut self) -> Result<&'a str, SvgError> {
        let quote = match self.remaining().as_bytes().first().copied() {
            Some(b'"') => b'"',
            Some(b'\'') => b'\'',
            _ => return Err(SvgError::MalformedXml),
        };
        self.pos += 1;
        let start = self.pos;
        let bytes = self.src.as_bytes();
        while self.pos < bytes.len() {
            let b = bytes[self.pos];
            if b == b'<' {
                // Unescaped `<` is illegal in XML attribute values.
                return Err(SvgError::MalformedXml);
            }
            if b == quote {
                let value = &self.src[start..self.pos];
                self.pos += 1;
                return Ok(value);
            }
            self.pos += 1;
        }
        Err(SvgError::MalformedXml)
    }

    fn emit_escaped_text(&mut self, value: &str) -> Result<(), SvgError> {
        self.emit_escaped(value, false)
    }

    fn emit_escaped_attr(&mut self, value: &str) -> Result<(), SvgError> {
        self.emit_escaped(value, true)
    }

    /// Copies the runs between markup characters whole. Every character
    /// replaced is ASCII, so each run starts and ends on a boundary.
    fn emit_escaped(&mut self, value: &str, quotes: bool) -> Result<(), SvgError> {
        let mut copied = 0;
        for (at, byte) in value.bytes().enumerate() {
            let escaped = match byte {
                b'&' => "&amp;",
                b'<' => "&lt;",
                b'>' => "&gt;",
                b'"' if quotes => "&quot;",
                _ => continue,
            };
            self.push_out(&value[copied..at])?;
            self.push_out(escaped)?;
            copied = at + 1;
        }
        self.push_out(&value[copied..])
    }
}

/// `name` in ASCII lowercase, copied only when it has a capital.
pub(crate) fn ascii_lowercase(name: &str) -> Cow<'_, str> {
    if name.bytes().any(|byte| byte.is_ascii_uppercase()) {
        Cow::Owned(name.to_ascii_lowercase())
    } else {
        Cow::Borrowed(name)
    }
}

/// Whether `attribute` is the `xmlns` declaration that names the namespace of
/// an element with this prefix.
fn declares_namespace_of(attribute: &str, prefix: Option<&str>) -> bool {
    match prefix {
        Some(prefix) => attribute.strip_prefix("xmlns:") == Some(prefix),
        None => attribute == "xmlns",
    }
}

fn is_xml_ws(ch: char) -> bool {
    matches!(ch, ' ' | '\t' | '\r' | '\n')
}

fn is_xml_name_start(ch: char) -> bool {
    ch.is_ascii_alphabetic() || ch == '_' || ch == ':' || !ch.is_ascii()
}

fn is_xml_name_char(ch: char) -> bool {
    is_xml_name_start(ch) || ch.is_ascii_digit() || matches!(ch, '-' | '.')
}

fn is_xml_name(s: &str) -> bool {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    is_xml_name_start(first) && chars.all(is_xml_name_char)
}

fn local_part(qname: &str) -> &str {
    qname.rsplit_once(':').map_or(qname, |(_, local)| local)
}

fn prefix_part(qname: &str) -> Option<&str> {
    qname.rsplit_once(':').map(|(prefix, _)| prefix)
}

fn starts_with_ignore_ascii_case(haystack: &str, prefix: &str) -> bool {
    haystack
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

fn contains_ignore_ascii_case(haystack: &str, needle: &str) -> bool {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.is_empty() {
        return true;
    }
    if n.len() > h.len() {
        return false;
    }
    h.windows(n.len()).any(|w| w.eq_ignore_ascii_case(n))
}

fn contains_css_import(value: &str) -> bool {
    value.contains('@') && contains_ignore_ascii_case(value, "@import")
}

/// Decodes the 5 standard XML entities and numeric character references.
/// Any unknown entity reference (e.g. `&payload;`) is stripped and flagged.
fn decode_entities(raw: &str) -> (Cow<'_, str>, bool) {
    if !raw.contains('&') {
        return (Cow::Borrowed(raw), false);
    }
    let mut out = String::with_capacity(raw.len());
    let mut had_disallowed = false;
    let mut rest = raw;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        let after = &rest[amp + 1..];
        let Some(semi) = after.find(';') else {
            out.push('&');
            rest = after;
            continue;
        };
        let entity = &after[..semi];
        rest = &after[semi + 1..];
        match entity {
            "amp" => out.push('&'),
            "lt" => out.push('<'),
            "gt" => out.push('>'),
            "quot" => out.push('"'),
            "apos" => out.push('\''),
            _ if entity.starts_with('#') => {
                let code = if let Some(hex) = entity
                    .strip_prefix("#x")
                    .or_else(|| entity.strip_prefix("#X"))
                {
                    u32::from_str_radix(hex, 16).ok()
                } else {
                    entity[1..].parse::<u32>().ok()
                };
                match code.and_then(char::from_u32) {
                    Some(ch) if is_valid_xml_char(ch) => out.push(ch),
                    _ => had_disallowed = true,
                }
            }
            _ => {
                // Unknown/custom entity (e.g. DTD entity expansion payload).
                had_disallowed = true;
            }
        }
    }
    out.push_str(rest);
    (Cow::Owned(out), had_disallowed)
}

fn is_valid_xml_char(ch: char) -> bool {
    let code = ch as u32;
    matches!(code, 0x9 | 0xA | 0xD | 0x20..=0xD7FF | 0xE000..=0xFFFD | 0x10000..=0x10FFFF)
}

/// Only allows same-document fragment references (`#id`) without control
/// characters or whitespace.
fn is_safe_fragment_ref(value: &str) -> bool {
    let Some(id) = value.strip_prefix('#') else {
        return false;
    };
    !id.is_empty()
        && !id
            .chars()
            .any(|c| c.is_ascii_control() || c.is_ascii_whitespace())
}

/// Returns `true` only if every `url(...)` occurrence in `value` targets a
/// same-document fragment (`url(#id)`).
fn fragment_urls_only(value: &str) -> bool {
    let mut remainder = value;
    while let Some(pos) = find_ignore_ascii_case(remainder, "url(") {
        let after = &remainder[pos + 4..];
        let Some(close) = after.find(')') else {
            return false;
        };
        let target = after[..close]
            .trim_matches(|c: char| matches!(c, ' ' | '\t' | '\r' | '\n' | '"' | '\''));
        if !is_safe_fragment_ref(target) {
            return false;
        }
        remainder = &after[close + 1..];
    }
    true
}

fn find_ignore_ascii_case(haystack: &str, needle: &str) -> Option<usize> {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.is_empty() {
        return Some(0);
    }
    if n.len() > h.len() {
        return None;
    }
    h.windows(n.len()).position(|w| w.eq_ignore_ascii_case(n))
}

fn allows_text_children(tag: &str) -> bool {
    matches!(tag, "text" | "tspan" | "textPath" | "title" | "desc")
}

/// Static geometry and text primitives permitted under
/// [`SvgSanitizeProfile::StrictInlineDiagram`].
fn strict_inline_diagram_element(local: &str) -> Option<&'static str> {
    match local {
        "svg" => Some("svg"),
        "g" => Some("g"),
        "rect" => Some("rect"),
        "circle" => Some("circle"),
        "ellipse" => Some("ellipse"),
        "line" => Some("line"),
        "polyline" => Some("polyline"),
        "polygon" => Some("polygon"),
        "path" => Some("path"),
        "text" => Some("text"),
        "tspan" => Some("tspan"),
        "title" => Some("title"),
        "desc" => Some("desc"),
        _ => None,
    }
}

/// Inert attributes permitted under [`SvgSanitizeProfile::StrictInlineDiagram`].
///
/// `style`, `href`, `xlink:href`, `src`, `xml:*`, and `on*` are deliberately excluded.
fn strict_inline_diagram_attribute(raw_name: &str) -> Option<&'static str> {
    if raw_name.contains(':') {
        return None;
    }
    match ascii_lowercase(raw_name).as_ref() {
        "viewbox" => Some("viewBox"),
        "width" => Some("width"),
        "height" => Some("height"),
        "role" => Some("role"),
        "aria-label" => Some("aria-label"),
        "class" => Some("class"),
        "x" => Some("x"),
        "y" => Some("y"),
        "x1" => Some("x1"),
        "y1" => Some("y1"),
        "x2" => Some("x2"),
        "y2" => Some("y2"),
        "cx" => Some("cx"),
        "cy" => Some("cy"),
        "r" => Some("r"),
        "rx" => Some("rx"),
        "ry" => Some("ry"),
        "d" => Some("d"),
        "points" => Some("points"),
        "fill" => Some("fill"),
        "fill-opacity" => Some("fill-opacity"),
        "stroke" => Some("stroke"),
        "stroke-width" => Some("stroke-width"),
        "stroke-dasharray" => Some("stroke-dasharray"),
        "stroke-linecap" => Some("stroke-linecap"),
        "stroke-linejoin" => Some("stroke-linejoin"),
        "stroke-opacity" => Some("stroke-opacity"),
        "opacity" => Some("opacity"),
        "font-family" => Some("font-family"),
        "font-size" => Some("font-size"),
        "font-weight" => Some("font-weight"),
        "font-style" => Some("font-style"),
        "text-anchor" => Some("text-anchor"),
        "dominant-baseline" => Some("dominant-baseline"),
        "dx" => Some("dx"),
        "dy" => Some("dy"),
        "transform" => Some("transform"),
        _ => None,
    }
}

/// Whether a raw attribute value holds an `&` that no `;` closes, or one
/// whose reference runs into another `&` (`&#117rl(`, `a &b`, `a&amp&lt;`).
/// [`decode_entities`] passes such an `&` through literally, but an HTML
/// parser decodes `&#117rl(` to `url(` without the `;`, so the value checked
/// would not be the value the browser reads.
fn has_unterminated_entity(raw: &str) -> bool {
    let mut rest = raw;
    while let Some(amp) = rest.find('&') {
        let after = &rest[amp + 1..];
        let Some(semi) = after.find(';') else {
            return true;
        };
        if after[..semi].contains('&') {
            return true;
        }
        rest = &after[semi + 1..];
    }
    false
}

/// Validates an entity-decoded attribute value under
/// [`SvgSanitizeProfile::StrictInlineDiagram`], rejecting active schemes,
/// `url(...)` references (including fragment URLs), CSS expressions, and
/// dangerous punctuation.
fn strict_diagram_attr_value_is_safe(decoded: &str) -> bool {
    // A control character has no business in a generated diagram's attribute,
    // and a browser drops it from a URL before reading the scheme.
    if decoded.contains(['<', '>', '\\', '@', '`'])
        || decoded.chars().any(|ch| ch.is_ascii_control())
    {
        return false;
    }
    // Everything refused below holds a `:`, a `(` or the `@` refused above, and
    // neither lowercasing nor dropping whitespace can add one.
    if !decoded.contains([':', '(']) {
        return true;
    }
    let has_forbidden = |s: &str| {
        s.contains("javascript:")
            || s.contains("vbscript:")
            || s.contains("data:")
            || s.contains("http:")
            || s.contains("https:")
            || s.contains("file:")
            || s.contains("url(")
            || s.contains("expression(")
            || s.contains("@import")
    };
    let lower = decoded.to_ascii_lowercase();
    if has_forbidden(&lower) {
        return false;
    }
    let compact: String = lower
        .chars()
        .filter(|ch| !ch.is_ascii_control() && !ch.is_ascii_whitespace())
        .collect();
    !has_forbidden(&compact)
}

/// Allowlist of static, non-active SVG elements. Returns canonical SVG case.
fn allowlisted_element(local: &str) -> Option<&'static str> {
    match ascii_lowercase(local).as_ref() {
        "svg" => Some("svg"),
        "g" => Some("g"),
        "defs" => Some("defs"),
        "symbol" => Some("symbol"),
        "use" => Some("use"),
        "switch" => Some("switch"),
        "title" => Some("title"),
        "desc" => Some("desc"),
        "path" => Some("path"),
        "rect" => Some("rect"),
        "circle" => Some("circle"),
        "ellipse" => Some("ellipse"),
        "line" => Some("line"),
        "polyline" => Some("polyline"),
        "polygon" => Some("polygon"),
        "text" => Some("text"),
        "tspan" => Some("tspan"),
        "textpath" => Some("textPath"),
        "lineargradient" => Some("linearGradient"),
        "radialgradient" => Some("radialGradient"),
        "stop" => Some("stop"),
        "pattern" => Some("pattern"),
        "clippath" => Some("clipPath"),
        "mask" => Some("mask"),
        "marker" => Some("marker"),
        "filter" => Some("filter"),
        "feblend" => Some("feBlend"),
        "fecolormatrix" => Some("feColorMatrix"),
        "fecomponenttransfer" => Some("feComponentTransfer"),
        "fecomposite" => Some("feComposite"),
        "feconvolvematrix" => Some("feConvolveMatrix"),
        "fediffuselighting" => Some("feDiffuseLighting"),
        "fedisplacementmap" => Some("feDisplacementMap"),
        "fedistantlight" => Some("feDistantLight"),
        "fedropshadow" => Some("feDropShadow"),
        "feflood" => Some("feFlood"),
        "fefunca" => Some("feFuncA"),
        "fefuncb" => Some("feFuncB"),
        "fefuncg" => Some("feFuncG"),
        "fefuncr" => Some("feFuncR"),
        "fegaussianblur" => Some("feGaussianBlur"),
        "femerge" => Some("feMerge"),
        "femergenode" => Some("feMergeNode"),
        "femorphology" => Some("feMorphology"),
        "feoffset" => Some("feOffset"),
        "fepointlight" => Some("fePointLight"),
        "fespecularlighting" => Some("feSpecularLighting"),
        "fespotlight" => Some("feSpotLight"),
        "fetile" => Some("feTile"),
        "feturbulence" => Some("feTurbulence"),
        _ => None,
    }
}

/// Allowlist of safe SVG attributes (geometry, presentation, filter params,
/// accessibility). Returns canonical attribute name.
fn allowlisted_attribute(raw_name: &str) -> Option<Cow<'static, str>> {
    if raw_name.eq_ignore_ascii_case("xml:lang") {
        return Some("xml:lang".into());
    }
    if raw_name.eq_ignore_ascii_case("xml:space") {
        return Some("xml:space".into());
    }
    // Reject any other namespaced attribute (`xlink:href` is handled earlier).
    if raw_name.contains(':') {
        return None;
    }
    let lower = ascii_lowercase(raw_name);
    if lower.starts_with("aria-")
        && lower.len() > 5
        && lower[5..]
            .chars()
            .all(|c| c.is_ascii_lowercase() || c == '-')
    {
        return Some(lower.into_owned().into());
    }

    let canonical: &'static str = match lower.as_ref() {
        // Core & accessibility
        "id" => "id",
        "class" => "class",
        "lang" => "lang",
        "version" => "version",
        "role" => "role",
        "tabindex" => "tabindex",
        // Geometry & layout
        "viewbox" => "viewBox",
        "preserveaspectratio" => "preserveAspectRatio",
        "x" => "x",
        "y" => "y",
        "x1" => "x1",
        "y1" => "y1",
        "x2" => "x2",
        "y2" => "y2",
        "cx" => "cx",
        "cy" => "cy",
        "r" => "r",
        "rx" => "rx",
        "ry" => "ry",
        "width" => "width",
        "height" => "height",
        "d" => "d",
        "points" => "points",
        "dx" => "dx",
        "dy" => "dy",
        "rotate" => "rotate",
        "textlength" => "textLength",
        "lengthadjust" => "lengthAdjust",
        "startoffset" => "startOffset",
        "method" => "method",
        "spacing" => "spacing",
        "pathlength" => "pathLength",
        "transform" => "transform",
        "transform-origin" => "transform-origin",
        "gradientunits" => "gradientUnits",
        "gradienttransform" => "gradientTransform",
        "spreadmethod" => "spreadMethod",
        "fx" => "fx",
        "fy" => "fy",
        "fr" => "fr",
        "offset" => "offset",
        "patternunits" => "patternUnits",
        "patterncontentunits" => "patternContentUnits",
        "patterntransform" => "patternTransform",
        "clippathunits" => "clipPathUnits",
        "maskunits" => "maskUnits",
        "maskcontentunits" => "maskContentUnits",
        "markerwidth" => "markerWidth",
        "markerheight" => "markerHeight",
        "markerunits" => "markerUnits",
        "refx" => "refX",
        "refy" => "refY",
        "orient" => "orient",
        "filterunits" => "filterUnits",
        "primitiveunits" => "primitiveUnits",
        // Presentation
        "fill" => "fill",
        "fill-opacity" => "fill-opacity",
        "fill-rule" => "fill-rule",
        "stroke" => "stroke",
        "stroke-opacity" => "stroke-opacity",
        "stroke-width" => "stroke-width",
        "stroke-linecap" => "stroke-linecap",
        "stroke-linejoin" => "stroke-linejoin",
        "stroke-miterlimit" => "stroke-miterlimit",
        "stroke-dasharray" => "stroke-dasharray",
        "stroke-dashoffset" => "stroke-dashoffset",
        "opacity" => "opacity",
        "color" => "color",
        "color-interpolation" => "color-interpolation",
        "color-interpolation-filters" => "color-interpolation-filters",
        "display" => "display",
        "visibility" => "visibility",
        "overflow" => "overflow",
        "clip-path" => "clip-path",
        "clip-rule" => "clip-rule",
        "mask" => "mask",
        "filter" => "filter",
        "marker-start" => "marker-start",
        "marker-mid" => "marker-mid",
        "marker-end" => "marker-end",
        "paint-order" => "paint-order",
        "shape-rendering" => "shape-rendering",
        "text-rendering" => "text-rendering",
        "image-rendering" => "image-rendering",
        "vector-effect" => "vector-effect",
        "mix-blend-mode" => "mix-blend-mode",
        "isolation" => "isolation",
        "stop-color" => "stop-color",
        "stop-opacity" => "stop-opacity",
        "flood-color" => "flood-color",
        "flood-opacity" => "flood-opacity",
        "lighting-color" => "lighting-color",
        "font-family" => "font-family",
        "font-size" => "font-size",
        "font-style" => "font-style",
        "font-variant" => "font-variant",
        "font-weight" => "font-weight",
        "font-stretch" => "font-stretch",
        "letter-spacing" => "letter-spacing",
        "word-spacing" => "word-spacing",
        "text-anchor" => "text-anchor",
        "text-decoration" => "text-decoration",
        "dominant-baseline" => "dominant-baseline",
        "alignment-baseline" => "alignment-baseline",
        "baseline-shift" => "baseline-shift",
        "direction" => "direction",
        "unicode-bidi" => "unicode-bidi",
        "writing-mode" => "writing-mode",
        // Filter primitive parameters
        "in" => "in",
        "in2" => "in2",
        "result" => "result",
        "mode" => "mode",
        "type" => "type",
        "values" => "values",
        "operator" => "operator",
        "k1" => "k1",
        "k2" => "k2",
        "k3" => "k3",
        "k4" => "k4",
        "stddeviation" => "stdDeviation",
        "edgemode" => "edgeMode",
        "order" => "order",
        "kernelmatrix" => "kernelMatrix",
        "divisor" => "divisor",
        "bias" => "bias",
        "targetx" => "targetX",
        "targety" => "targetY",
        "preservealpha" => "preserveAlpha",
        "surfacescale" => "surfaceScale",
        "diffuseconstant" => "diffuseConstant",
        "specularconstant" => "specularConstant",
        "specularexponent" => "specularExponent",
        "scale" => "scale",
        "xchannelselector" => "xChannelSelector",
        "ychannelselector" => "yChannelSelector",
        "azimuth" => "azimuth",
        "elevation" => "elevation",
        "pointsatx" => "pointsAtX",
        "pointsaty" => "pointsAtY",
        "pointsatz" => "pointsAtZ",
        "limitingconeangle" => "limitingConeAngle",
        "radius" => "radius",
        "basefrequency" => "baseFrequency",
        "numoctaves" => "numOctaves",
        "seed" => "seed",
        "stitchtiles" => "stitchTiles",
        "tablevalues" => "tableValues",
        "slope" => "slope",
        "intercept" => "intercept",
        "amplitude" => "amplitude",
        "exponent" => "exponent",
        "z" => "z",
        _ => return None,
    };
    Some(canonical.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_safe_vector_geometry_and_strips_comments_and_doctype() {
        let input = br##"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
<!-- Exported from Design Tool -->
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">
  <defs>
    <linearGradient id="g1"><stop offset="0%" stop-color="#000"/><stop offset="100%" stop-color="#fff"/></linearGradient>
  </defs>
  <rect x="0" y="0" width="24" height="24" fill="url(#g1)"/>
  <circle cx="12" cy="12" r="6" stroke="#111" stroke-width="2"/>
  <text x="12" y="16">Hello &amp; World</text>
</svg>"##;

        let sanitized = sanitize_svg(input).expect("valid SVG");
        assert!(sanitized.stripped_unsafe, "DOCTYPE sets stripped_unsafe");
        let output = std::str::from_utf8(&sanitized.bytes).unwrap();
        assert!(output.starts_with(XML_DECLARATION));
        assert!(!output.contains("DOCTYPE"));
        assert!(!output.contains("Exported from Design Tool"));
        assert!(output.contains("<linearGradient id=\"g1\">"));
        assert!(output.contains("fill=\"url(#g1)\""));
        assert!(output.contains("<circle cx=\"12\" cy=\"12\" r=\"6\""));
        assert!(output.contains("<text x=\"12\" y=\"16\">Hello &amp; World</text>"));
    }

    #[test]
    fn strips_active_elements_event_handlers_styles_and_external_urls() {
        let input = br##"<?xml-stylesheet href="https://evil.invalid/x.css"?>
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"
     onload="alert(1)" xml:base="https://evil.invalid/">
  <script>alert('xss')</script>
  <style>@import url('https://evil.invalid/s.css');</style>
  <foreignObject width="100" height="100"><body xmlns="http://www.w3.org/1999/xhtml"><script>x()</script></body></foreignObject>
  <animate attributeName="href" to="https://evil.invalid/x"/>
  <rect width="10" height="10" onclick="evil()" style="fill:url(https://evil.invalid/a)" fill="url(https://evil.invalid/b)"/>
  <use xlink:href="https://evil.invalid/sprite.svg#a"/>
  <use href="#local-ok"/>
  <rect width="5" height="5" fill="#09f"/>
</svg>"##;

        let sanitized = sanitize_svg(input).expect("sanitized");
        assert!(sanitized.stripped_unsafe);
        let output = std::str::from_utf8(&sanitized.bytes).unwrap();
        assert!(!output.contains("xml-stylesheet"));
        assert!(!output.contains("onload"));
        assert!(!output.contains("onclick"));
        assert!(!output.contains("xml:base"));
        assert!(!output.contains("<script"));
        assert!(!output.contains("alert"));
        assert!(!output.contains("<style"));
        assert!(!output.contains("style="));
        assert!(!output.contains("foreignObject"));
        assert!(!output.contains("<animate"));
        assert!(!output.contains("evil.invalid"));
        assert!(output.contains("href=\"#local-ok\""));
        assert!(output.contains("<rect width=\"5\" height=\"5\" fill=\"#09f\"/>"));
    }

    #[test]
    fn strips_entity_obfuscated_external_urls_and_custom_entities() {
        let input = br#"<!DOCTYPE svg [<!ENTITY payload "boom">]>
<svg xmlns="http://www.w3.org/2000/svg">
  <rect width="10" height="10" fill="&#117;rl(https://evil.invalid/p.png)"/>
  <use href="&#106;avascript:alert(1)"/>
  <text>&payload;safe</text>
</svg>"#;

        let sanitized = sanitize_svg(input).expect("sanitized");
        assert!(sanitized.stripped_unsafe);
        let output = std::str::from_utf8(&sanitized.bytes).unwrap();
        assert!(!output.contains("evil.invalid"));
        assert!(!output.contains("javascript:"));
        assert!(!output.contains("payload"));
        assert!(output.contains("<text>safe</text>"));
    }

    #[test]
    fn enforces_byte_depth_element_and_attribute_bounds() {
        let oversized = vec![b' '; MAX_SVG_BYTES + 1];
        assert_eq!(sanitize_svg(&oversized), Err(SvgError::TooLarge));

        let too_deep = format!(
            "<svg xmlns=\"http://www.w3.org/2000/svg\">{}{}</svg>",
            "<g>".repeat(MAX_SVG_DEPTH),
            "</g>".repeat(MAX_SVG_DEPTH),
        );
        assert_eq!(sanitize_svg(too_deep.as_bytes()), Err(SvgError::TooDeep));

        let too_many_elements = format!(
            "<svg xmlns=\"http://www.w3.org/2000/svg\">{}</svg>",
            "<g/>".repeat(MAX_SVG_ELEMENTS),
        );
        assert_eq!(
            sanitize_svg(too_many_elements.as_bytes()),
            Err(SvgError::TooManyElements)
        );

        let eight = "<g a='1' b='2' c='3' d='4' e='5' f='6' g='7' h='8'/>";
        let too_many_attrs = format!(
            "<svg xmlns=\"http://www.w3.org/2000/svg\">{}<g a='1'/></svg>",
            eight.repeat(MAX_SVG_ATTRIBUTES / 8),
        );
        assert_eq!(
            sanitize_svg(too_many_attrs.as_bytes()),
            Err(SvgError::TooManyAttributes)
        );
    }

    /// Duplicates are found pairwise up to `MAX_PAIRWISE_ATTRIBUTES` and with a
    /// set past it; both, and the step between them, must refuse one.
    #[test]
    fn refuses_a_repeated_attribute_however_many_there_are() {
        let root = "<svg xmlns=\"http://www.w3.org/2000/svg\">";
        for count in (1..=MAX_PAIRWISE_ATTRIBUTES + 3).chain([500]) {
            let attributes: String = (0..count).map(|n| format!(" a{n}='1'")).collect();
            let distinct = format!("{root}<g{attributes}/></svg>");
            assert!(
                sanitize_svg(distinct.as_bytes()).is_ok(),
                "{count} distinct"
            );
            for repeated in [0, count / 2, count - 1] {
                let input = format!("{root}<g{attributes} a{repeated}='2'/></svg>");
                assert_eq!(
                    sanitize_svg(input.as_bytes()),
                    Err(SvgError::MalformedXml),
                    "a{repeated} again after {count}"
                );
            }
        }
    }

    #[test]
    fn strict_values_are_refused_in_any_case_and_spacing() {
        let sanitize = |value: &str| {
            let svg = format!("<svg xmlns=\"{SVG_NAMESPACE}\"><g transform=\"{value}\"/></svg>");
            sanitize_svg_with_profile(
                svg.as_bytes(),
                MAX_SVG_BYTES,
                SvgSanitizeProfile::StrictInlineDiagram,
            )
        };
        for value in [
            "JavaScript:x",
            "java script :x",
            "VBSCRIPT:x",
            "d a t a:x",
            "HTTPS://x",
            "file:x",
            "URL(#a)",
            "u r l (#a)",
            "&#85;RL(#a)",
            "Expression(x)",
            "@import x",
            "a`b",
            "a\\b",
        ] {
            assert_eq!(sanitize(value), Err(SvgError::UnsafeContent), "{value}");
        }
        for value in [
            "translate(1 2) rotate(3)",
            "a: b",
            "url",
            "import",
            "é &amp; ü",
        ] {
            let output = sanitize(value).expect(value).bytes;
            let expected = format!("<g transform=\"{value}\"/>");
            assert!(
                String::from_utf8(output).unwrap().contains(&expected),
                "{value}"
            );
        }
    }

    #[test]
    fn supports_utf8_and_utf16_but_rejects_utf32_and_non_svg() {
        let src = r#"<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg"><rect width="1" height="1"/></svg>"#;
        let mut utf8_bom = vec![0xEF, 0xBB, 0xBF];
        utf8_bom.extend_from_slice(src.as_bytes());
        let mut utf16_le = vec![0xFF, 0xFE];
        for u in src.encode_utf16() {
            utf16_le.extend_from_slice(&u.to_le_bytes());
        }
        let mut utf16_be = vec![0xFE, 0xFF];
        for u in src.encode_utf16() {
            utf16_be.extend_from_slice(&u.to_be_bytes());
        }

        for candidate in [src.as_bytes(), &utf8_bom, &utf16_le, &utf16_be] {
            let res = sanitize_svg(candidate).expect("valid encoding");
            assert!(!res.stripped_unsafe);
        }

        let mut utf32_le = vec![0xFF, 0xFE, 0x00, 0x00];
        for ch in src.chars() {
            utf32_le.extend_from_slice(&(ch as u32).to_le_bytes());
        }
        assert_eq!(sanitize_svg(&utf32_le), Err(SvgError::UnsupportedEncoding));
        assert_eq!(
            sanitize_svg(b"<html><svg></svg></html>"),
            Err(SvgError::NotSvgRoot)
        );
    }

    #[test]
    fn strict_inline_diagram_profile_emits_canonical_inline_svg_and_fails_closed() {
        let clean = br#"<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="Flow" viewBox="0 0 200 100" class="mermaid-svg"><rect x="10" y="10" width="80" height="40" rx="6" class="md-node" /><text x="50" y="34" text-anchor="middle" class="md-label">A &amp; B</text></svg>"#;
        let sanitized =
            sanitize_svg_with_profile(clean, 64 * 1024, SvgSanitizeProfile::StrictInlineDiagram)
                .expect("clean diagram must pass");
        assert!(!sanitized.stripped_unsafe);
        let out = std::str::from_utf8(&sanitized.bytes).unwrap();
        assert!(
            !out.starts_with("<?xml"),
            "inline SVG must omit XML declaration: {out}"
        );
        assert!(out.starts_with("<svg xmlns=\"http://www.w3.org/2000/svg\""));
        assert!(out.contains(
            "<rect x=\"10\" y=\"10\" width=\"80\" height=\"40\" rx=\"6\" class=\"md-node\"/>"
        ));
        assert!(out.contains(
            "<text x=\"50\" y=\"34\" text-anchor=\"middle\" class=\"md-label\">A &amp; B</text>"
        ));

        for hostile in [
            br#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="&#117;rl(https://evil.invalid/p.png)" x="0" y="0" width="10" height="10"/></svg>"#.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="url(#local)" x="0" y="0" width="10" height="10"/></svg>"#.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg"><text x="0" y="10">&unknown;hi</text></svg>"#.as_slice(),
            br##"<svg xmlns="http://www.w3.org/2000/svg"><use href="#local"/></svg>"##.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg"><rect style="fill:red" x="0" y="0" width="10" height="10"/></svg>"#.as_slice(),
            br#"<svg xmlns="http://www.w3.org/2000/svg"><!-- comment --></svg>"#.as_slice(),
            br#"<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg"></svg>"#.as_slice(),
        ] {
            assert_eq!(
                sanitize_svg_with_profile(hostile, 64 * 1024, SvgSanitizeProfile::StrictInlineDiagram),
                Err(SvgError::UnsafeContent),
                "must fail closed for: {}",
                String::from_utf8_lossy(hostile)
            );
        }
    }
}
