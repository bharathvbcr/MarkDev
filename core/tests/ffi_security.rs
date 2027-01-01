//! C FFI integration and property tests for bounded SVG sanitization and
//! canonical URL scheme classification.

use std::ptr;

use proptest::prelude::*;

use markdev::ffi::{
    md_svg_bytes, md_svg_free, md_svg_sanitize, md_svg_stripped_unsafe, md_url_classify,
};
use markdev::html::{classify_url, sanitize_svg, UrlPolicyClass, MAX_SVG_BYTES, MAX_URL_BYTES};

#[test]
fn ffi_svg_sanitize_round_trip_cleans_unsafe_constructs_and_frees_deterministically() {
    let hostile = br##"<?xml version="1.0"?>
<!DOCTYPE svg [<!ENTITY x "boom">]>
<?xml-stylesheet href="https://evil.invalid/a.css"?>
<!-- design tool metadata -->
<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)" viewBox="0 0 16 16">
  <script>alert(1)</script>
  <foreignObject><body><script>x()</script></body></foreignObject>
  <rect width="16" height="16" fill="#0969da" onclick="evil()" style="fill:url(https://evil.invalid/x)"/>
  <use href="https://evil.invalid/ext.svg#a"/>
  <use href="#ok"/>
  <text>&x;clean</text>
</svg>"##;

    unsafe {
        let handle = md_svg_sanitize(hostile.as_ptr(), hostile.len(), MAX_SVG_BYTES);
        assert!(
            !handle.is_null(),
            "hostile SVG should sanitize into clean output"
        );
        assert!(md_svg_stripped_unsafe(handle));

        let mut count: usize = 0;
        let ptr = md_svg_bytes(handle, &mut count);
        assert!(!ptr.is_null());
        assert!(count > 0);

        let out = std::str::from_utf8(std::slice::from_raw_parts(ptr, count)).unwrap();
        assert!(out.starts_with("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"));
        assert!(!out.contains("DOCTYPE"));
        assert!(!out.contains("xml-stylesheet"));
        assert!(!out.contains("onload"));
        assert!(!out.contains("onclick"));
        assert!(!out.contains("<script"));
        assert!(!out.contains("foreignObject"));
        assert!(!out.contains("evil.invalid"));
        assert!(!out.contains("style="));
        assert!(out.contains("<rect width=\"16\" height=\"16\" fill=\"#0969da\"/>"));
        assert!(out.contains("href=\"#ok\""));
        assert!(out.contains("<text>clean</text>"));

        md_svg_free(handle);
    }
}

#[test]
fn ffi_svg_sanitize_handles_null_empty_oversized_and_malformed_inputs_safely() {
    unsafe {
        // Null/empty/oversized inputs return null cleanly.
        assert!(md_svg_sanitize(ptr::null(), 0, MAX_SVG_BYTES).is_null());
        assert!(md_svg_sanitize(ptr::null(), 10, MAX_SVG_BYTES).is_null());
        assert!(md_svg_sanitize(b"<svg/>".as_ptr(), 6, 3).is_null());
        assert!(md_svg_sanitize(b"<html></html>".as_ptr(), 13, MAX_SVG_BYTES).is_null());
        assert!(md_svg_sanitize(b"<svg><rect></svg>".as_ptr(), 17, MAX_SVG_BYTES).is_null());

        // Null handle queries fail closed without crashing.
        let mut count: usize = 99;
        assert!(md_svg_bytes(ptr::null(), &mut count).is_null());
        assert_eq!(count, 0);
        assert!(md_svg_bytes(ptr::null(), ptr::null_mut()).is_null());
        assert!(md_svg_stripped_unsafe(ptr::null()));
        md_svg_free(ptr::null_mut());
    }
}

#[test]
fn ffi_svg_clean_vector_reports_not_stripped_unsafe() {
    let clean = br#"<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><circle cx="2" cy="2" r="2" fill="black"/></svg>"#;
    unsafe {
        let handle = md_svg_sanitize(clean.as_ptr(), clean.len(), MAX_SVG_BYTES);
        assert!(!handle.is_null());
        assert!(!md_svg_stripped_unsafe(handle));
        let mut count: usize = 0;
        let ptr = md_svg_bytes(handle, &mut count);
        let out = std::str::from_utf8(std::slice::from_raw_parts(ptr, count)).unwrap();
        assert!(out.contains("<circle cx=\"2\" cy=\"2\" r=\"2\" fill=\"black\"/>"));
        md_svg_free(handle);
    }
}

#[test]
fn ffi_url_classify_matches_rust_policy_and_handles_edge_cases() {
    let cases = [
        ("https://example.com/path", UrlPolicyClass::ExternalHttp),
        ("http://example.com", UrlPolicyClass::ExternalHttp),
        ("mailto:a@example.com", UrlPolicyClass::ExternalAction),
        ("tel:+15550100", UrlPolicyClass::ExternalAction),
        ("//cdn.example.com/a.png", UrlPolicyClass::ProtocolRelative),
        ("#section", UrlPolicyClass::Fragment),
        ("./docs/note.md", UrlPolicyClass::DocumentPath),
        ("file:///tmp/vault/Note.md", UrlPolicyClass::FileUrl),
        ("markdev-wiki://Note", UrlPolicyClass::InternalWiki),
        ("markdev-footnote://1", UrlPolicyClass::InternalFootnote),
        ("javascript:alert(1)", UrlPolicyClass::Disallowed),
        (" \tjava\nscript:alert(1)", UrlPolicyClass::Disallowed),
        ("vbscript:msgbox(1)", UrlPolicyClass::Disallowed),
        ("data:text/html,<script>", UrlPolicyClass::Disallowed),
        ("ssh://evil.example", UrlPolicyClass::Disallowed),
        ("foo:bar", UrlPolicyClass::Disallowed),
        ("file://evil.example/share", UrlPolicyClass::Disallowed),
        (r"file:\\evil.example\share", UrlPolicyClass::Disallowed),
        (r"file:/\evil.example/share", UrlPolicyClass::Disallowed),
        (r"file:\/evil.example/share", UrlPolicyClass::Disallowed),
        (r"\\evil.com/x", UrlPolicyClass::Disallowed),
        (r"/\evil.com/x", UrlPolicyClass::Disallowed),
        (r"\/evil.com/x", UrlPolicyClass::Disallowed),
        (" \t/\\\nevil.com/x", UrlPolicyClass::Disallowed),
        (" \t\\\\\nevil.com/x", UrlPolicyClass::Disallowed),
        ("file://evil.example\\share", UrlPolicyClass::Disallowed),
        ("file:\\\\evil.example\\share", UrlPolicyClass::Disallowed),
        ("file:/\\evil.example/share", UrlPolicyClass::Disallowed),
        ("file:\\/evil.example/share", UrlPolicyClass::Disallowed),
        ("\\\\evil.com/x", UrlPolicyClass::Disallowed),
        ("/\\evil.com/x", UrlPolicyClass::Disallowed),
        ("\\/evil.com/x", UrlPolicyClass::Disallowed),
    ];

    for (input, expected) in cases {
        let rust_res = classify_url(input);
        let ffi_res = unsafe { md_url_classify(input.as_ptr(), input.len()) };
        assert_eq!(rust_res, expected, "Rust mismatch for {input:?}");
        assert_eq!(ffi_res, expected as u8, "FFI mismatch for {input:?}");
    }

    unsafe {
        assert_eq!(
            md_url_classify(ptr::null(), 0),
            UrlPolicyClass::Disallowed as u8
        );
        assert_eq!(
            md_url_classify(ptr::null(), 5),
            UrlPolicyClass::Disallowed as u8
        );
        let bad_utf8 = [0xFFu8, 0xFE, 0xFD];
        assert_eq!(
            md_url_classify(bad_utf8.as_ptr(), bad_utf8.len()),
            UrlPolicyClass::Disallowed as u8
        );
        let huge = "a".repeat(MAX_URL_BYTES + 1);
        assert_eq!(
            md_url_classify(huge.as_ptr(), huge.len()),
            UrlPolicyClass::Disallowed as u8
        );
    }
}

proptest! {
    #[test]
    fn sanitized_svg_output_never_contains_active_constructs_and_is_idempotent(
        width in 1u32..1000,
        height in 1u32..1000,
        payload in "[a-zA-Z0-9_ :/.?=#-]{0,40}",
        event in prop_oneof!["onload", "onclick", "onerror", "onmouseover"],
        tag in prop_oneof!["script", "foreignObject", "iframe", "style", "animate"],
    ) {
        let svg = format!(
            "<!DOCTYPE svg><svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{width}\" height=\"{height}\" {event}=\"{payload}\">\
             <{tag}>{payload}</{tag}>\
             <rect width=\"{width}\" height=\"{height}\" fill=\"#123456\" style=\"background:url(https://evil.invalid)\"/>\
             </svg>"
        );
        let first = sanitize_svg(svg.as_bytes()).expect("valid SVG with unsafe constructs should sanitize");
        let text = std::str::from_utf8(&first.bytes).unwrap();
        let lower = text.to_ascii_lowercase();
        prop_assert!(!lower.contains("<!doctype"));
        prop_assert!(!lower.contains("<script"));
        prop_assert!(!lower.contains("<foreignobject"));
        prop_assert!(!lower.contains("<iframe"));
        prop_assert!(!lower.contains("<style"));
        prop_assert!(!lower.contains("<animate"));
        let event_needle = format!(" {event}=");
        let rect_needle = format!("<rect width=\"{width}\" height=\"{height}\" fill=\"#123456\"/>");
        prop_assert!(!lower.contains(&event_needle));
        prop_assert!(!lower.contains(" style="));
        prop_assert!(text.contains(&rect_needle));

        // Sanitizing already-sanitized output must succeed cleanly and be idempotent.
        let second = sanitize_svg(&first.bytes).expect("sanitized SVG must re-parse cleanly");
        prop_assert!(!second.stripped_unsafe);
        prop_assert_eq!(first.bytes, second.bytes);
    }
}

#[cfg(feature = "mermaid")]
#[test]
fn ffi_mermaid_render_handles_gantt_dark_light_unsupported_and_errors_safely() {
    use markdev::ffi::{
        md_mermaid_error_bytes, md_mermaid_free, md_mermaid_is_unsupported, md_mermaid_kind,
        md_mermaid_render, md_mermaid_render_with_appearance, md_mermaid_svg_bytes,
        MERMAID_APPEARANCE_DARK, MERMAID_APPEARANCE_HIGH_CONTRAST_DARK,
        MERMAID_APPEARANCE_HIGH_CONTRAST_LIGHT, MERMAID_APPEARANCE_LIGHT, MERMAID_KIND_GANTT,
        MERMAID_KIND_NONE,
    };

    unsafe {
        // Null with nonzero len and invalid UTF-8 must return null cleanly.
        assert!(md_mermaid_render(ptr::null(), 4, false).is_null());
        let bad_utf8 = [0xFFu8, 0xFE, 0xFD];
        assert!(md_mermaid_render(bad_utf8.as_ptr(), bad_utf8.len(), false).is_null());
        assert!(md_mermaid_render_with_appearance(
            ptr::null(),
            4,
            MERMAID_APPEARANCE_HIGH_CONTRAST_DARK
        )
        .is_null());

        // Null handle accessors are safe no-ops.
        let mut count = 99usize;
        assert!(md_mermaid_svg_bytes(ptr::null(), &mut count).is_null());
        assert_eq!(count, 0);
        assert!(md_mermaid_error_bytes(ptr::null(), &mut count).is_null());
        assert_eq!(count, 0);
        assert_eq!(md_mermaid_kind(ptr::null()), MERMAID_KIND_NONE);
        assert!(!md_mermaid_is_unsupported(ptr::null()));
        md_mermaid_free(ptr::null_mut());

        // Valid Gantt renders cleanly across all four appearances with inline theme attrs.
        let gantt = b"gantt\n  title Release\n  dateFormat YYYY-MM-DD\n  section S\n  Task :a1, 2024-01-01, 30d";
        for appearance in [
            MERMAID_APPEARANCE_LIGHT,
            MERMAID_APPEARANCE_DARK,
            MERMAID_APPEARANCE_HIGH_CONTRAST_LIGHT,
            MERMAID_APPEARANCE_HIGH_CONTRAST_DARK,
        ] {
            let handle = md_mermaid_render_with_appearance(gantt.as_ptr(), gantt.len(), appearance);
            assert!(!handle.is_null());
            assert_eq!(md_mermaid_kind(handle), MERMAID_KIND_GANTT);
            assert!(!md_mermaid_is_unsupported(handle));

            let mut svg_len = 0usize;
            let svg_ptr = md_mermaid_svg_bytes(handle, &mut svg_len);
            assert!(!svg_ptr.is_null());
            assert!(svg_len > 0);
            let svg = std::str::from_utf8(std::slice::from_raw_parts(svg_ptr, svg_len)).unwrap();
            assert!(svg.starts_with("<svg "));
            assert!(svg.ends_with("</svg>"));
            assert!(svg.contains("fill=") || svg.contains("stroke="));
            assert!(!svg.to_ascii_lowercase().contains("<script"));

            let mut err_len = 99usize;
            assert!(md_mermaid_error_bytes(handle, &mut err_len).is_null());
            assert_eq!(err_len, 0);
            md_mermaid_free(handle);
        }

        // Legacy md_mermaid_render wrapper continues to work for light and dark.
        for dark in [false, true] {
            let handle = md_mermaid_render(gantt.as_ptr(), gantt.len(), dark);
            assert!(!handle.is_null());
            assert_eq!(md_mermaid_kind(handle), MERMAID_KIND_GANTT);
            md_mermaid_free(handle);
        }

        // Unsupported diagram type (e.g. xychart-beta) is flagged via md_mermaid_is_unsupported.
        let xychart = b"xychart-beta\n  x-axis [a, b]\n  bar [1, 2]";
        let handle = md_mermaid_render(xychart.as_ptr(), xychart.len(), false);
        assert!(!handle.is_null());
        assert_eq!(md_mermaid_kind(handle), MERMAID_KIND_NONE);
        assert!(md_mermaid_is_unsupported(handle));
        let mut svg_len = 99usize;
        assert!(md_mermaid_svg_bytes(handle, &mut svg_len).is_null());
        assert_eq!(svg_len, 0);
        let mut err_len = 0usize;
        assert!(!md_mermaid_error_bytes(handle, &mut err_len).is_null());
        assert!(err_len > 0);
        md_mermaid_free(handle);

        // Malformed Gantt (no tasks) returns an error with unsupported == false.
        let empty_gantt = b"gantt\n  title Empty";
        let handle = md_mermaid_render(empty_gantt.as_ptr(), empty_gantt.len(), false);
        assert!(!handle.is_null());
        assert_eq!(md_mermaid_kind(handle), MERMAID_KIND_NONE);
        assert!(!md_mermaid_is_unsupported(handle));
        let mut err_len = 0usize;
        let err_ptr = md_mermaid_error_bytes(handle, &mut err_len);
        assert!(!err_ptr.is_null());
        assert!(err_len > 0);
        md_mermaid_free(handle);

        // Extreme Gantt durations return bounded error handles instead of panicking or hanging.
        let extreme_gantt_cases: [&[u8]; 4] = [
            b"gantt\n  dateFormat YYYY-MM-DD\n  Task :a1, 2026-01-01, 9223372036854775807d",
            b"gantt\n  dateFormat YYYY-MM-DD\n  Task :a1, 2026-01-01, 9223372036854775807w",
            b"gantt\n  dateFormat YYYY-MM-DD\n  Task :a1, 2026-01-01, 9223372036854775807h",
            b"gantt\n  dateFormat YYYY-MM-DD\n  excludes weekends\n  Task :a1, 2026-01-01, 500000000d",
        ];
        for src in extreme_gantt_cases {
            let handle = md_mermaid_render_with_appearance(
                src.as_ptr(),
                src.len(),
                MERMAID_APPEARANCE_LIGHT,
            );
            assert!(!handle.is_null());
            assert_eq!(md_mermaid_kind(handle), MERMAID_KIND_NONE);
            assert!(!md_mermaid_is_unsupported(handle));
            let mut svg_len = 99usize;
            assert!(md_mermaid_svg_bytes(handle, &mut svg_len).is_null());
            assert_eq!(svg_len, 0);
            let mut err_len = 0usize;
            let err_ptr = md_mermaid_error_bytes(handle, &mut err_len);
            assert!(!err_ptr.is_null());
            assert!(err_len > 0);
            md_mermaid_free(handle);
        }

        // High-contrast FFI entry point produces distinct sanitized SVGs for light and dark.
        let flow = b"flowchart LR\n  A[Start] --> B[End]";
        for dark in [false, true] {
            let std_handle = markdev::ffi::md_mermaid_render_with_contrast(
                flow.as_ptr(),
                flow.len(),
                dark,
                false,
            );
            let hc_handle = markdev::ffi::md_mermaid_render_with_contrast(
                flow.as_ptr(),
                flow.len(),
                dark,
                true,
            );
            assert!(!std_handle.is_null());
            assert!(!hc_handle.is_null());

            let mut std_len = 0usize;
            let std_ptr = md_mermaid_svg_bytes(std_handle, &mut std_len);
            let mut hc_len = 0usize;
            let hc_ptr = md_mermaid_svg_bytes(hc_handle, &mut hc_len);
            assert!(!std_ptr.is_null() && std_len > 0);
            assert!(!hc_ptr.is_null() && hc_len > 0);

            let std_svg =
                std::str::from_utf8(std::slice::from_raw_parts(std_ptr, std_len)).unwrap();
            let hc_svg = std::str::from_utf8(std::slice::from_raw_parts(hc_ptr, hc_len)).unwrap();
            assert_ne!(std_svg, hc_svg);
            assert!(hc_svg.starts_with("<svg "));
            assert!(hc_svg.ends_with("</svg>"));

            md_mermaid_free(std_handle);
            md_mermaid_free(hc_handle);
        }
    }
}

/// The native editor draws Mermaid through `md_mermaid_render`, so the fixes
/// #25 made to the HTML path are asserted here on the path the app takes: a
/// Gantt title is not carried into an `aria-label` the sanitizer refuses, and
/// a deeply nested sequence block never asks for a frame of negative width.
#[cfg(feature = "mermaid")]
#[test]
fn ffi_mermaid_renders_punctuated_gantt_titles_and_deeply_nested_sequence_blocks() {
    use markdev::ffi::{
        md_mermaid_error_bytes, md_mermaid_free, md_mermaid_kind, md_mermaid_render,
        md_mermaid_svg_bytes, MERMAID_KIND_GANTT, MERMAID_KIND_SEQUENCE,
    };

    /// Renders through the FFI and returns the SVG, or panics with Rust's reason.
    unsafe fn render(source: &str, dark: bool) -> (u8, String) {
        let handle = md_mermaid_render(source.as_ptr(), source.len(), dark);
        assert!(!handle.is_null(), "no handle for {source}");
        let mut svg_len = 0usize;
        let svg_ptr = md_mermaid_svg_bytes(handle, &mut svg_len);
        if svg_ptr.is_null() {
            let mut err_len = 0usize;
            let err_ptr = md_mermaid_error_bytes(handle, &mut err_len);
            let reason = if err_ptr.is_null() {
                String::from("(no error recorded)")
            } else {
                String::from_utf8_lossy(std::slice::from_raw_parts(err_ptr, err_len)).into_owned()
            };
            md_mermaid_free(handle);
            panic!("native render failed: {reason}\nsource:\n{source}");
        }
        let svg = std::str::from_utf8(std::slice::from_raw_parts(svg_ptr, svg_len))
            .expect("SVG is UTF-8")
            .to_owned();
        let kind = md_mermaid_kind(handle);
        md_mermaid_free(handle);
        (kind, svg)
    }

    /// Every `width` attribute on a `<rect`, parsed as a number.
    fn rect_widths(svg: &str) -> Vec<f64> {
        svg.split("<rect")
            .skip(1)
            .map(|tail| {
                let element = &tail[..tail.find('>').expect("rect is closed")];
                let start = element.find(" width=\"").expect("rect has a width") + 8;
                let rest = &element[start..];
                let value = &rest[..rest.find('"').expect("width is quoted")];
                value
                    .parse::<f64>()
                    .unwrap_or_else(|_| panic!("unparseable rect width {value:?}"))
            })
            .collect()
    }

    unsafe {
        for title in [
            "Release @team",
            "Sync via https://example.test",
            "Ship @core over https: and data: on the same line",
        ] {
            let source = format!(
                "gantt\n  title {title}\n  dateFormat YYYY-MM-DD\n  section Core\n  Build :done, b1, 2026-01-01, 2d"
            );
            for dark in [false, true] {
                let (kind, svg) = render(&source, dark);
                assert_eq!(kind, MERMAID_KIND_GANTT, "{title}");
                assert!(svg.contains(title), "the title must still be drawn: {svg}");
            }
        }

        let mut nested = String::from("sequenceDiagram\n  A->>B: Start\n");
        for level in 0..25 {
            nested.push_str(&format!("  loop Level {level}\n"));
        }
        nested.push_str("  B-->>A: Inner\n");
        for _ in 0..25 {
            nested.push_str("  end\n");
        }
        for dark in [false, true] {
            let (kind, svg) = render(&nested, dark);
            assert_eq!(kind, MERMAID_KIND_SEQUENCE);
            let widths = rect_widths(&svg);
            assert!(widths.len() >= 25, "expected a frame per block: {svg}");
            for width in widths {
                assert!(
                    width.is_finite() && width > 0.0,
                    "a nested block drew a rect {width} wide: {svg}"
                );
            }
        }
    }
}
