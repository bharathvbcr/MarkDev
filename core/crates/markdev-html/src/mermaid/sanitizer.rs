//! Strict allowlist sanitizer for generated Mermaid SVG markup.
//!
//! Delegates to the canonical entity-decoding XML sanitizer in [`crate::svg`]
//! under [`crate::svg::SvgSanitizeProfile::StrictInlineDiagram`]. Any active
//! element (`<script>`, `<foreignObject>`, `<use>`, `<image>`, `<a>`,
//! `<style>`, `<animate>`, …), event handler (`on*`), active URL scheme
//! (`javascript:`, `vbscript:`, `data:`), entity-obfuscated `url(...)`, unknown
//! XML entity, comment, processing instruction, or external reference (`href`,
//! `xlink:href`, `src`) causes sanitization to fail closed (`None`) so the
//! caller falls back to the preserved source block.

use crate::svg::{sanitize_svg_with_profile, SvgSanitizeProfile};

/// Validates `markup` against the strict inline-diagram SVG profile and returns
/// canonical re-escaped inline SVG, or `None` if any disallowed element,
/// attribute, entity, or value appears.
pub fn sanitize_svg(markup: &str, max_bytes: usize) -> Option<String> {
    if markup.is_empty() || markup.len() > max_bytes {
        return None;
    }
    let trimmed = markup.trim();
    if !trimmed.starts_with("<svg") || !trimmed.ends_with("</svg>") {
        return None;
    }

    let sanitized = sanitize_svg_with_profile(
        trimmed.as_bytes(),
        max_bytes,
        SvgSanitizeProfile::StrictInlineDiagram,
    )
    .ok()?;
    if sanitized.stripped_unsafe {
        return None;
    }
    let out = String::from_utf8(sanitized.bytes).ok()?;
    if out.len() > max_bytes {
        return None;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::sanitize_svg;

    const LIMIT: usize = 64 * 1024;

    #[test]
    fn allows_clean_static_svg_and_emits_canonical_xml() {
        let svg = r#"<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="Flow" viewBox="0 0 200 100" class="mermaid-svg"><rect x="10" y="10" width="80" height="40" rx="6" class="md-node" /><text x="50" y="34" text-anchor="middle" class="md-label">A &amp; B</text></svg>"#;
        let expected = r#"<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="Flow" viewBox="0 0 200 100" class="mermaid-svg"><rect x="10" y="10" width="80" height="40" rx="6" class="md-node"/><text x="50" y="34" text-anchor="middle" class="md-label">A &amp; B</text></svg>"#;
        let out = sanitize_svg(svg, LIMIT).expect("clean static SVG must pass");
        assert_eq!(out, expected);
        // Canonical output is idempotent on re-sanitization.
        assert_eq!(sanitize_svg(&out, LIMIT).as_deref(), Some(expected));
    }

    #[test]
    fn rejects_script_foreign_object_and_active_elements() {
        let payloads = [
            r#"<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><foreignObject width="100" height="100"><body xmlns="http://www.w3.org/1999/xhtml"><img src="x" onerror="alert(1)"/></body></foreignObject></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><a href="javascript:alert(1)"><text x="0" y="10">x</text></a></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><use href="https://evil.example/x.svg#a"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><image href="https://evil.example/a.png"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><style>@import url(https://evil.example/a.css);</style></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><animate attributeName="href" to="javascript:alert(1)"/></svg>"#,
        ];
        for payload in payloads {
            assert_eq!(sanitize_svg(payload, LIMIT), None, "must reject: {payload}");
        }
    }

    #[test]
    fn rejects_event_handlers_urls_and_entity_obfuscations_in_attributes() {
        let payloads = [
            r#"<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)"></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><rect onclick="alert(1)" x="0" y="0" width="10" height="10"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="url(https://evil.example/x)" x="0" y="0" width="10" height="10"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="&#117;rl(https://evil.example/x)" x="0" y="0" width="10" height="10"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="&#x75;rl(#local)" x="0" y="0" width="10" height="10"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><rect style="background:url(x)" x="0" y="0" width="10" height="10"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text x="0" y="10" aria-label="javascript:alert(1)">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text x="0" y="10" aria-label="&#106;avascript:alert(1)">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text x="0" y="10">&payload;ok</text></svg>"#,
            r#"<svg xmlns="http://evil.example/svg"></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><!-- comment --></svg>"#,
        ];
        for payload in payloads {
            assert_eq!(sanitize_svg(payload, LIMIT), None, "must reject: {payload}");
        }
    }

    #[test]
    fn rejects_entity_obfuscated_and_unknown_entities_in_attributes() {
        let payloads = [
            r#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="&#117;rl(https://evil.example/x)"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="&#x75;rl(https://evil.example/x)"/></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="&#106;avascript:alert(1)">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="java&#x09;script:alert(1)">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="&evil;">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="&#0;">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="&lt;script&gt;">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="&#117rl(https://evil.example/x)"/></svg>"#,
        ];
        for payload in payloads {
            assert_eq!(sanitize_svg(payload, LIMIT), None, "must reject: {payload}");
        }

        // Clean Mermaid SVG with standard &amp; in text and attribute still passes.
        let clean = r#"<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="A &amp; B"><text x="0" y="10">A &amp; B</text></svg>"#;
        assert_eq!(sanitize_svg(clean, LIMIT).as_deref(), Some(clean));
    }

    #[test]
    fn rejects_unterminated_entities_and_control_characters_on_their_own() {
        // Each payload is refused for one reason only: no scheme, `url(` or
        // markup survives decoding, so the entity or control check is what
        // has to catch it.
        let payloads = [
            r##"<svg xmlns="http://www.w3.org/2000/svg"><rect fill="&#117rl(#a)"/></svg>"##,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="a &b">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="a&amp&lt;">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="a&#x9;b">ok</text></svg>"#,
            r#"<svg xmlns="http://www.w3.org/2000/svg"><text aria-label="a&#10;b">ok</text></svg>"#,
        ];
        let accepted: Vec<&str> = payloads
            .into_iter()
            .filter(|payload| sanitize_svg(payload, LIMIT).is_some())
            .collect();
        assert!(accepted.is_empty(), "must reject: {accepted:#?}");
    }

    #[test]
    fn rejects_unbalanced_tags_and_oversized_output() {
        assert_eq!(
            sanitize_svg(
                r#"<svg xmlns="http://www.w3.org/2000/svg"><g></svg>"#,
                LIMIT
            ),
            None
        );
        let small = r#"<svg xmlns="http://www.w3.org/2000/svg"><rect x="0" y="0" width="1" height="1"/></svg>"#;
        assert_eq!(sanitize_svg(small, 20), None);
    }
}
