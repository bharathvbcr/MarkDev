//
//  SyntaxHighlighter.swift
//  MarkDevKit
//
//  Code-fence highlighting, bridged from the Rust tree-sitter core.
//

import AppKit

#if canImport(CMarkDev)
    import CMarkDev
#endif

/// A highlighted token class. Mirrors `HighlightKind` in
/// `core/crates/markdev-highlight/src/lib.rs` — append cases, never renumber.
public enum HighlightKind: UInt16, Sendable, CaseIterable {
    case keyword = 0
    case string = 1
    case number = 2
    case comment = 3
    case function = 4
    case type = 5
    case constant = 6
    case variable = 7
    case `operator` = 8
    case punctuation = 9
    case attribute = 10
}

/// A highlighted range, relative to the code block's own text.
public struct HighlightSpan: Sendable, Equatable {
    public let range: NSRange
    public let kind: HighlightKind

    public init(range: NSRange, kind: HighlightKind) {
        self.range = range
        self.kind = kind
    }
}

/// Highlights fenced code, caching results.
///
/// Highlighting is pure — the same language and text always give the same
/// spans — so results are cached by content. Without it, every restyle would
/// reparse every visible code block through tree-sitter, on the keystroke
/// path.
@MainActor
public final class SyntaxHighlighter {
    public static let shared = SyntaxHighlighter()

    public static let maximumCodeBytes = Int(MDMAX_HIGHLIGHT_CODE_BYTES)
    public static let maximumLanguageBytes = Int(MDMAX_HIGHLIGHT_LANGUAGE_BYTES)
    public static let maximumSpans = Int(MDMAX_HIGHLIGHT_SPANS)
    public static let maximumCachedBytes = 16 * 1_024 * 1_024
    public static let maximumCachedEntries = 256

    private struct Key: Hashable {
        let language: String
        let code: String
    }

    private struct Entry {
        let spans: [HighlightSpan]
        let cost: Int
    }

    private var cache: [Key: Entry] = [:]
    /// Recency order, least recently used first; see ``touch``.
    private var order: [Key] = []
    /// Bounded so a long session cannot accumulate every code block ever
    /// scrolled past.
    private let maximumEntries: Int
    private let maximumBytes: Int
    private(set) var cachedByteCost = 0

    public convenience init() {
        self.init(
            maximumEntries: Self.maximumCachedEntries,
            maximumBytes: Self.maximumCachedBytes)
    }

    init(maximumEntries: Int, maximumBytes: Int) {
        self.maximumEntries = max(0, maximumEntries)
        self.maximumBytes = max(0, maximumBytes)
    }

    var cachedEntryCount: Int { cache.count }

    /// Empties the cache.
    ///
    /// Only measurements need this. The cache holds 256 blocks, so a document
    /// with more fences than that starts a second pass warm where a smaller
    /// one starts warm throughout — which quietly turns a scaling test into a
    /// measurement of the cache instead of the code.
    public func removeAllCachedSpans() {
        cache.removeAll()
        order.removeAll()
        cachedByteCost = 0
    }

    /// Whether a grammar exists for `language`.
    public func supports(_ language: String) -> Bool {
        #if canImport(CMarkDev)
            guard BoundedText.fitsUTF8(language, maximum: Self.maximumLanguageBytes) else {
                return false
            }
            var bytes = Array(language.utf8)
            return bytes.withUnsafeMutableBufferPointer { buffer in
                md_highlight_supports(buffer.baseAddress, UInt(buffer.count)) == 1
            }
        #else
            return false
        #endif
    }

    /// Whether `spans` would answer from the cache.
    ///
    /// Only measurements need this; it deliberately does not count as a use,
    /// so a test can probe without changing who eviction would take.
    func isCached(language: String, code: String) -> Bool {
        guard BoundedText.fitsUTF8(language, maximum: Self.maximumLanguageBytes),
            BoundedText.fitsUTF8(code, maximum: Self.maximumCodeBytes)
        else { return false }
        return cache[Key(language: language, code: code)] != nil
    }

    /// Highlights `code`, or returns empty when the language is unknown.
    public func spans(language: String?, code: String) -> [HighlightSpan] {
        guard let language, !language.isEmpty, !code.isEmpty,
            BoundedText.fitsUTF8(language, maximum: Self.maximumLanguageBytes),
            BoundedText.fitsUTF8(code, maximum: Self.maximumCodeBytes)
        else { return [] }

        let key = Key(language: language, code: code)
        if let cached = cache[key] {
            touch(key)
            return cached.spans
        }

        guard let computed = compute(language: language, code: code) else { return [] }
        admit(computed, for: key)
        return computed
    }

    /// Moves `key` to the most recently used end of ``order``.
    ///
    /// Eviction takes the least *recently used* entry, not the oldest
    /// inserted one: scrolling back over early fences is use, and those
    /// blocks stay warm — where insertion-order eviction re-ran tree-sitter
    /// on every pass back through a long document. With 256 entries at most,
    /// the linear scan costs far less than the parse it prevents.
    private func touch(_ key: Key) {
        guard let index = order.firstIndex(of: key) else { return }
        order.remove(at: index)
        order.append(key)
    }

    private func admit(_ spans: [HighlightSpan], for key: Key) {
        let spanBytes = spans.count.multipliedReportingOverflow(
            by: MemoryLayout<HighlightSpan>.stride)
        guard !spanBytes.overflow else { return }
        let first = key.language.utf8.count.addingReportingOverflow(key.code.utf8.count)
        guard !first.overflow else { return }
        let total = first.partialValue.addingReportingOverflow(spanBytes.partialValue)
        guard !total.overflow, total.partialValue <= maximumBytes, maximumEntries > 0 else { return }

        while cache.count >= maximumEntries || cachedByteCost > maximumBytes - total.partialValue {
            guard let evicted = order.first else { return }
            order.removeFirst()
            if let removed = cache.removeValue(forKey: evicted) {
                cachedByteCost -= removed.cost
            }
        }
        let entry = Entry(spans: spans, cost: total.partialValue)
        cache[key] = entry
        order.append(key)
        cachedByteCost += entry.cost
    }

    /// `nil` means the core refused malformed or oversized output. A valid
    /// unknown language is the distinct successful value `[]` and may cache.
    private func compute(language: String, code: String) -> [HighlightSpan]? {
        #if canImport(CMarkDev)
            guard BoundedText.fitsUTF8(language, maximum: Self.maximumLanguageBytes),
                BoundedText.fitsUTF8(code, maximum: Self.maximumCodeBytes)
            else { return nil }
            var languageBytes = Array(language.utf8)
            var bytes = Array(code.utf8)
            guard let handle = languageBytes.withUnsafeMutableBufferPointer({ languageBuffer in
                bytes.withUnsafeMutableBufferPointer { codeBuffer in
                    md_highlight(
                        languageBuffer.baseAddress,
                        UInt(languageBuffer.count),
                        codeBuffer.baseAddress,
                        UInt(codeBuffer.count))
                    }
                })
            else { return nil }
            defer { md_highlight_free(handle) }

            var rawCount: UInt = 0
            let base = md_highlight_spans(handle, &rawCount)
            guard let count = MarkdownBridge.acceptedCount(
                rawCount, maximum: Self.maximumSpans)
            else { return nil }
            guard count == 0 || base != nil else { return nil }
            guard let base else { return [] }

            let codeLength = (code as NSString).length
            var result: [HighlightSpan] = []
            result.reserveCapacity(count)
            for raw in UnsafeBufferPointer(start: base, count: count) {
                guard let kind = HighlightKind(rawValue: raw.kind),
                    raw.end >= raw.start,
                    let start = Int(exactly: raw.start),
                    let end = Int(exactly: raw.end),
                    end <= codeLength
                else { return nil }
                result.append(
                    HighlightSpan(
                        range: NSRange(location: start, length: end - start),
                        kind: kind))
            }
            return result
        #else
            return nil
        #endif
    }

}

extension EditorTheme {
    /// Colour for a highlighted token, calibrated to meet WCAG 2.2 Level AA
    /// (4.5:1) against both the page and the tinted code panel across all four
    /// macOS appearances.
    public func color(for kind: HighlightKind) -> NSColor {
        switch kind {
        case .keyword:
            Self.adaptive(
                "syntaxKeyword",
                light: NSColor(srgbRed: 0.678, green: 0.078, blue: 0.341, alpha: 1),
                dark: NSColor(srgbRed: 1.000, green: 0.420, blue: 0.576, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.533, green: 0.055, blue: 0.310, alpha: 1),
                highContrastDark: NSColor(srgbRed: 1.000, green: 0.580, blue: 0.698, alpha: 1))
        case .string:
            Self.adaptive(
                "syntaxString",
                light: NSColor(srgbRed: 0.718, green: 0.110, blue: 0.110, alpha: 1),
                dark: NSColor(srgbRed: 1.000, green: 0.478, blue: 0.439, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.557, green: 0.000, blue: 0.000, alpha: 1),
                highContrastDark: NSColor(srgbRed: 1.000, green: 0.620, blue: 0.588, alpha: 1))
        case .number:
            Self.adaptive(
                "syntaxNumber",
                light: NSColor(srgbRed: 0.604, green: 0.290, blue: 0.000, alpha: 1),
                dark: NSColor(srgbRed: 1.000, green: 0.702, blue: 0.278, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.459, green: 0.212, blue: 0.000, alpha: 1),
                highContrastDark: NSColor(srgbRed: 1.000, green: 0.788, blue: 0.471, alpha: 1))
        case .comment:
            Self.adaptive(
                "syntaxComment",
                light: NSColor(srgbRed: 0.322, green: 0.345, blue: 0.376, alpha: 1),
                dark: NSColor(srgbRed: 0.635, green: 0.667, blue: 0.706, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.204, green: 0.227, blue: 0.251, alpha: 1),
                highContrastDark: NSColor(srgbRed: 0.784, green: 0.816, blue: 0.855, alpha: 1))
        case .function:
            Self.adaptive(
                "syntaxFunction",
                light: NSColor(srgbRed: 0.000, green: 0.333, blue: 0.722, alpha: 1),
                dark: NSColor(srgbRed: 0.376, green: 0.690, blue: 1.000, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.000, green: 0.239, blue: 0.541, alpha: 1),
                highContrastDark: NSColor(srgbRed: 0.549, green: 0.784, blue: 1.000, alpha: 1))
        case .type:
            Self.adaptive(
                "syntaxType",
                light: NSColor(srgbRed: 0.039, green: 0.400, blue: 0.439, alpha: 1),
                dark: NSColor(srgbRed: 0.298, green: 0.831, blue: 0.910, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.024, green: 0.302, blue: 0.329, alpha: 1),
                highContrastDark: NSColor(srgbRed: 0.486, green: 0.910, blue: 0.973, alpha: 1))
        case .constant:
            Self.adaptive(
                "syntaxConstant",
                light: NSColor(srgbRed: 0.431, green: 0.157, blue: 0.659, alpha: 1),
                dark: NSColor(srgbRed: 0.792, green: 0.545, blue: 1.000, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.322, green: 0.102, blue: 0.510, alpha: 1),
                highContrastDark: NSColor(srgbRed: 0.867, green: 0.698, blue: 1.000, alpha: 1))
        case .variable:
            .labelColor
        case .operator:
            Self.adaptive(
                "syntaxOperator",
                light: NSColor(srgbRed: 0.224, green: 0.231, blue: 0.690, alpha: 1),
                dark: NSColor(srgbRed: 0.580, green: 0.596, blue: 1.000, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.153, green: 0.161, blue: 0.522, alpha: 1),
                highContrastDark: NSColor(srgbRed: 0.710, green: 0.722, blue: 1.000, alpha: 1))
        case .punctuation:
            Self.adaptive(
                "syntaxPunctuation",
                light: NSColor(srgbRed: 0.322, green: 0.345, blue: 0.376, alpha: 1),
                dark: NSColor(srgbRed: 0.651, green: 0.682, blue: 0.722, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.204, green: 0.227, blue: 0.251, alpha: 1),
                highContrastDark: NSColor(srgbRed: 0.800, green: 0.831, blue: 0.871, alpha: 1))
        case .attribute:
            Self.adaptive(
                "syntaxAttribute",
                light: NSColor(srgbRed: 0.490, green: 0.341, blue: 0.000, alpha: 1),
                dark: NSColor(srgbRed: 1.000, green: 0.839, blue: 0.267, alpha: 1),
                highContrastLight: NSColor(srgbRed: 0.369, green: 0.251, blue: 0.000, alpha: 1),
                highContrastDark: NSColor(srgbRed: 1.000, green: 0.898, blue: 0.502, alpha: 1))
        }
    }
}
