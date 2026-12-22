//
//  BoundedSVGValidator.swift
//  MarkDevKit
//
//  Unified Rust-backed bounded SVG sanitization and validation over C FFI.
//

import Foundation

#if canImport(CMarkDev)
    import CMarkDev
#endif

/// Vector formats that MarkDev can render at a caller-selected size.
///
/// This is the shared filename boundary for ingestion and rendering. Keeping
/// the byte ceiling here prevents PDF from accidentally taking the raster
/// reader's much larger allowance while SVG takes the intended vector limit.
enum BoundedVectorImageFormat {
    case svg
    case pdf

    #if canImport(CMarkDev)
        static let maximumBytes = Int(MDMAX_SVG_BYTES)
    #else
        static let maximumBytes = 1_048_576
    #endif

    init?(filenameExtension: String) {
        switch filenameExtension.lowercased() {
        case "svg": self = .svg
        case "pdf": self = .pdf
        default: return nil
        }
    }
}

enum BoundedSVGValidator {
    #if canImport(CMarkDev)
        static let maximumElements = Int(MDMAX_SVG_ELEMENTS)
        static let maximumAttributes = Int(MDMAX_SVG_ATTRIBUTES)
        static let maximumDepth = Int(MDMAX_SVG_DEPTH)
    #else
        static let maximumElements = 16_384
        static let maximumAttributes = 65_536
        static let maximumDepth = 128
    #endif

    /// Sanitizes raw SVG bytes through the canonical Rust allowlist sanitizer
    /// (`md_svg_sanitize`), enforcing byte, element, attribute, and depth
    /// bounds before any XML allocation occurs. Returns clean UTF-8 SVG bytes
    /// or `nil` when the input is oversized, malformed, or not an SVG.
    static func sanitize(_ data: Data, maximumBytes: Int) -> Data? {
        guard maximumBytes > 0, !data.isEmpty, data.count <= maximumBytes else { return nil }
        #if canImport(CMarkDev)
            let handle = data.withUnsafeBytes { rawBuffer in
                rawBuffer.bindMemory(to: UInt8.self).baseAddress.flatMap { base in
                    md_svg_sanitize(base, UInt(data.count), UInt(maximumBytes))
                }
            }
            guard let handle else { return nil }
            defer { md_svg_free(handle) }

            var count: UInt = 0
            guard let bytes = md_svg_bytes(handle, &count), count > 0 else { return nil }
            return Data(bytes: bytes, count: Int(count))
        #else
            return nil
        #endif
    }

    /// Strict validation via the canonical Rust sanitizer: returns `true` only
    /// when the input parses cleanly within bounds and contains no unsafe or
    /// disallowed constructs (DTDs, entities, PIs, active elements, `on*`
    /// handlers, inline styles, or external URLs).
    static func validatesImportedAsset(_ data: Data, maximumBytes: Int) -> Bool {
        guard maximumBytes > 0, !data.isEmpty, data.count <= maximumBytes else { return false }
        #if canImport(CMarkDev)
            let handle = data.withUnsafeBytes { rawBuffer in
                rawBuffer.bindMemory(to: UInt8.self).baseAddress.flatMap { base in
                    md_svg_sanitize(base, UInt(data.count), UInt(maximumBytes))
                }
            }
            guard let handle else { return false }
            defer { md_svg_free(handle) }
            return !md_svg_stripped_unsafe(handle)
        #else
            return false
        #endif
    }

    /// Full bounded SVG verification through the Rust sanitizer (replaces the
    /// legacy root-only XMLParser check).
    static func identifiesSVG(_ data: Data, maximumBytes: Int) -> Bool {
        sanitize(data, maximumBytes: maximumBytes) != nil
    }
}

/// Outcome of rendering Mermaid source via MarkDev's shared pure-Rust FFI engine.
enum RustMermaidRenderResult {
    /// Sanitized standalone SVG bytes ready for vector rasterisation.
    case svg(Data)
    /// Diagram kind is outside the six canonical Rust types (e.g. `xychart-beta`).
    case unsupported
    /// Syntax error, budget overflow, or disallowed directive (`click`, remote theme).
    case failure(String)
    /// `CMarkDev` C FFI is not linked in this build target.
    case unavailable
}

/// Bridges MarkDevKit's native diagram pipeline to `markdev-html`'s shared
/// pure-Rust Mermaid IR and allowlist-sanitized standalone SVG renderer.
enum RustMermaidRenderer {
    static func render(
        _ source: String,
        dark: Bool,
        highContrast: Bool = false
    ) -> RustMermaidRenderResult {
        #if canImport(CMarkDev)
            let appearance = SemanticPalette.Appearance(dark: dark, highContrast: highContrast).rawValue
            let utf8 = Data(source.utf8)
            let handle = utf8.withUnsafeBytes { rawBuffer in
                if utf8.isEmpty {
                    return md_mermaid_render_with_appearance(nil, 0, appearance)
                }
                return rawBuffer.bindMemory(to: UInt8.self).baseAddress.flatMap { base in
                    md_mermaid_render_with_appearance(base, UInt(utf8.count), appearance)
                }
            }
            guard let handle else {
                return .failure("Could not decode Mermaid diagram source")
            }
            defer { md_mermaid_free(handle) }

            var svgCount: UInt = 0
            if let svgPtr = md_mermaid_svg_bytes(handle, &svgCount), svgCount > 0 {
                return .svg(Data(bytes: svgPtr, count: Int(svgCount)))
            }
            if md_mermaid_is_unsupported(handle) {
                return .unsupported
            }
            var errorCount: UInt = 0
            if let errPtr = md_mermaid_error_bytes(handle, &errorCount), errorCount > 0 {
                let message = String(
                    decoding: UnsafeBufferPointer(start: errPtr, count: Int(errorCount)),
                    as: UTF8.self
                )
                return .failure(message)
            }
            return .failure("Could not render Mermaid diagram")
        #else
            return .unavailable
        #endif
    }
}
