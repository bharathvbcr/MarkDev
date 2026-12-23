//
//  LinkClick.swift
//  MarkDevKit
//
//  Pure classification of an editor link click — backed by the canonical
//  Rust URL scheme policy over C FFI.
//

import Foundation

#if canImport(CMarkDev)
    import CMarkDev
#endif

/// Canonical URL scheme classification backed by Rust (`md_url_classify`).
public enum URLPolicyClass: UInt8, Equatable, Sendable {
    case disallowed = 0
    case externalHttp = 1
    case externalAction = 2
    case protocolRelative = 3
    case fragment = 4
    case documentPath = 5
    case fileUrl = 6
    case internalWiki = 7
    case internalFootnote = 8
}

/// Shared URL scheme policy delegating directly to the Rust core over FFI.
public enum URLPolicy {
    /// Classifies `raw` under the canonical MarkDev URL scheme policy.
    public static func classify(_ raw: String) -> URLPolicyClass {
        #if canImport(CMarkDev)
            let utf8 = Array(raw.utf8)
            let code: UInt8 = utf8.withUnsafeBufferPointer { buffer in
                md_url_classify(buffer.baseAddress, UInt(buffer.count))
            }
            switch code {
            case UInt8(MDURL_CLASS_EXTERNAL_HTTP): return .externalHttp
            case UInt8(MDURL_CLASS_EXTERNAL_ACTION): return .externalAction
            case UInt8(MDURL_CLASS_PROTOCOL_RELATIVE): return .protocolRelative
            case UInt8(MDURL_CLASS_FRAGMENT): return .fragment
            case UInt8(MDURL_CLASS_DOCUMENT_PATH): return .documentPath
            case UInt8(MDURL_CLASS_FILE_URL): return .fileUrl
            case UInt8(MDURL_CLASS_INTERNAL_WIKI): return .internalWiki
            case UInt8(MDURL_CLASS_INTERNAL_FOOTNOTE): return .internalFootnote
            default: return .disallowed
            }
        #else
            return .disallowed
        #endif
    }

    /// Whether `href` is permitted on an inline HTML `<a>` anchor parsed by ``HTMLFlow``.
    public static func isAllowedAnchorHref(_ href: String) -> Bool {
        classify(href) != .disallowed
    }
}

/// What ``MarkdownTextView.clicked(onLink:at:)`` should do with a URL.
public enum LinkClick: Equatable, Sendable {
    /// A `[[wikilink]]` carried on the `markdev-wiki` scheme.
    case wiki(String)
    /// A footnote reference on the `markdev-footnote` scheme.
    case footnote(String)
    /// In-document jump — `#heading` only, never a path.
    case heading(String)
    /// Scheme-less relative path, or local `file:` that the workspace must resolve.
    case document(String)
    /// Approved external URL (`http`, `https`, `mailto`, `tel`, or protocol-relative).
    case external
    /// Unapproved or unsafe URL scheme that must never be forwarded to AppKit.
    case blocked
}

extension LinkClick {
    /// Classifies whatever `NSTextView.clicked(onLink:at:)` was handed — a
    /// `URL`, or the `String` a `.link` attribute may hold instead.
    ///
    /// Anything that is not a URL is `.blocked`, not passed on. AppKit would
    /// otherwise receive a link nothing here has classified, which is exactly
    /// the path the scheme allowlist exists to close.
    ///
    /// A `String` is the link text itself, so the Rust policy reads it before
    /// `URL(string:)` gets the chance to percent-encode it: Foundation turns
    /// `\\host/x` into `%5C%5Chost/x`, which no longer looks like the network
    /// path it is.
    public static func classify(link: Any) -> LinkClick {
        if let raw = link as? String {
            guard URLPolicy.classify(raw) != .disallowed, let url = URL(string: raw) else {
                return .blocked
            }
            return classify(url)
        }
        guard let url = link as? URL else { return .blocked }
        return classify(url)
    }

    /// Classifies `url` without side effects — tests exercise this directly.
    ///
    /// The `URL` a click carries is not the text that was written: the styler
    /// percent-encodes scheme-less destinations and Foundation encodes what it
    /// cannot parse, so `\\evil.com/x` arrives as `%5C%5Cevil.com/x`. The
    /// written text is recovered by decoding once (the inverse of both
    /// encodings), and the Rust policy must accept it as well as the encoded
    /// form. Decoding only ever adds a refusal: a URL whose text cannot be
    /// recovered is blocked, and the action still follows the encoded form.
    public static func classify(_ url: URL) -> LinkClick {
        let encoded = url.absoluteString
        guard let written = encoded.removingPercentEncoding,
            URLPolicy.classify(written) != .disallowed
        else { return .blocked }
        switch URLPolicy.classify(encoded) {
        case .internalWiki:
            let target = (url.host(percentEncoded: false) ?? url.absoluteString)
                .replacingOccurrences(of: "\(MarkdownStyler.wikiLinkScheme)://", with: "")
            return .wiki(target.removingPercentEncoding ?? target)
        case .internalFootnote:
            let target = (url.host(percentEncoded: false) ?? url.absoluteString)
                .replacingOccurrences(of: "\(MarkdownStyler.footnoteScheme)://", with: "")
            return .footnote(target.removingPercentEncoding ?? target)
        case .fragment:
            return .heading(headingAnchor(from: url))
        case .documentPath:
            if isHeadingOnly(url) {
                return .heading(headingAnchor(from: url))
            }
            return .document(documentDestination(from: url))
        case .fileUrl:
            return .document(documentDestination(from: url))
        case .externalHttp, .externalAction, .protocolRelative:
            return .external
        case .disallowed:
            return .blocked
        }
    }

    /// `#Parsing`, or a URL whose path is empty and whose fragment is set.
    private static func isHeadingOnly(_ url: URL) -> Bool {
        let absolute = url.absoluteString
        if absolute.hasPrefix("#") { return true }
        if url.scheme != nil { return false }
        // Protocol-relative `//host/...` is not a heading and not a document.
        if absolute.hasPrefix("//") { return false }
        let path = url.path
        let fragment = url.fragment
        return path.isEmpty && fragment != nil && !(fragment?.isEmpty ?? true)
    }

    private static func headingAnchor(from url: URL) -> String {
        if let fragment = url.fragment, !fragment.isEmpty {
            return fragment.removingPercentEncoding ?? fragment
        }
        let trimmed = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        return trimmed.removingPercentEncoding ?? trimmed
    }

    /// Percent-decoded destination, including a trailing `#anchor` when present.
    private static func documentDestination(from url: URL) -> String {
        if url.scheme?.lowercased() == "file" {
            var path = url.path
            if let fragment = url.fragment, !fragment.isEmpty {
                path += "#\(fragment)"
            }
            return path.removingPercentEncoding ?? path
        }

        // Scheme-less: the styler percent-encoded the raw dest (so `#` became
        // `%23`). Decode once, then the follow path can split the anchor.
        let raw = url.absoluteString
        if raw.hasPrefix("//") {
            // Classifier already sends protocol-relative elsewhere when it has
            // a scheme; a bare `//` string still lands here as scheme-less.
            return raw
        }
        return raw.removingPercentEncoding ?? raw
    }
}

/// How a resolved local path should be opened from a document link.
public enum DocumentLinkOpenKind: Equatable, Sendable {
    case markdownNote
    case directory
    case otherFile
    case missing

    /// Pure: filesystem shape plus whether the URL is Markdown.
    public static func classify(
        isDirectory: Bool,
        isRegularFile: Bool,
        isMarkdown: Bool
    ) -> DocumentLinkOpenKind {
        if isDirectory { return .directory }
        if isRegularFile {
            return isMarkdown ? .markdownNote : .otherFile
        }
        return .missing
    }
}
