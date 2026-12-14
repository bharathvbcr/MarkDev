//
//  IncrementalDocument.swift
//  MarkDevKit
//
//  Swift owner of a Rust `Document`, which skips reparsing when it can.
//

import Foundation

#if canImport(CMarkDev)
    import CMarkDev
#endif

/// A Markdown document that reparses only when an edit could have changed
/// something structural.
///
/// # The two copies
///
/// Rust holds its own copy of the text, and `NSTextStorage` holds another.
/// That is the price of keeping the parser off the main actor's data
/// structures, and it means the two can drift — a missed edit, an undo path
/// that bypasses the delegate — after which every later edit would be applied
/// at the wrong offsets and the styling would be quietly wrong.
///
/// Rather than trust that never happens, ``apply(range:replacement:fullText:)``
/// compares lengths after each edit and rebuilds from the authoritative Swift
/// text on mismatch. Drift then costs one full parse instead of silent
/// corruption.
public final class IncrementalDocument {
    /// Result of applying an incremental edit to the document.
    public enum ApplyOutcome: Equatable, Sendable {
        /// The edit was absorbed by shifting existing offsets without a reparse.
        case shifted
        /// The document was reparsed in full.
        case reparsed
        /// The edit was rejected by the parser or boundary checks; stale handle
        /// and parsed state have been cleared so the editor must not apply old
        /// ranges to mutated storage.
        case rejected(ParseError)
    }

    /// The current parse.
    public private(set) var parsed: ParsedDocument = .empty

    /// The error reported by the most recent rejected ``apply`` or ``rebuild``,
    /// or `nil` when the last operation succeeded.
    public private(set) var lastError: ParseError?

    /// Number of edits that avoided a reparse entirely, for diagnostics.
    public private(set) var shiftedEdits = 0
    /// Number of edits that required a full reparse.
    public private(set) var fullReparses = 0
    /// Number of times the Rust and Swift copies drifted and were resynced.
    public private(set) var resyncs = 0
    /// Edits refused before crossing the FFI boundary or rejected by the parser.
    public private(set) var rejectedEdits = 0

    /// The syntax extensions currently active for parsing and incremental reparsing.
    public private(set) var extensions: MarkdownSyntaxExtensions

    #if canImport(CMarkDev)
        private var handle: OpaquePointer?
    #endif

    public init(text: String, extensions: MarkdownSyntaxExtensions = .obsidianVault) {
        self.extensions = extensions
        rebuild(from: text, extensions: extensions)
    }

    public convenience init(
        text: String,
        dialectPolicy: MarkdownDialectPolicy,
        vaultRoot: URL? = nil,
        fileAccess: MarkdownFileAccess = .unrestricted
    ) {
        self.init(
            text: text,
            extensions: dialectPolicy.resolve(vaultRoot: vaultRoot, fileAccess: fileAccess)
        )
    }

    deinit {
        #if canImport(CMarkDev)
            if let handle { md_document_free(handle) }
        #endif
    }

    /// Drops the Rust incremental handle and resets ``parsed`` to ``ParsedDocument/empty``.
    public func clear() {
        #if canImport(CMarkDev)
            if let handle {
                md_document_free(handle)
                self.handle = nil
            }
        #endif
        parsed = .empty
    }

    /// Applies an edit and refreshes ``parsed``.
    ///
    /// - Parameters:
    ///   - range: the replaced range, in UTF-16 units of the text *before*
    ///     the edit.
    ///   - replacement: the text now occupying that range.
    ///   - fullText: the authoritative text after the edit, used to resync if
    ///     the two copies disagree or when recovering from plain-text fallback.
    /// - Returns: `.shifted` when offsets shifted without reparsing, `.reparsed`
    ///   when a full reparse succeeded, or `.rejected(ParseError)` when the
    ///   parser refused the edit (after clearing stale handle and parse state).
    @discardableResult
    public func apply(range: NSRange, replacement: String, fullText: String) -> ApplyOutcome {
        guard MarkdownReadLimits.acceptedDocumentByteCount(fullText) != nil,
            MarkdownReadLimits.acceptedDocumentByteCount(replacement) != nil
        else {
            clear()
            lastError = .sourceTooLarge
            rejectedEdits += 1
            return .rejected(.sourceTooLarge)
        }
        guard range.location >= 0, range.length >= 0 else {
            clear()
            lastError = .invalidInput
            rejectedEdits += 1
            return .rejected(.invalidInput)
        }
        let (rangeEnd, rangeOverflow) = range.location.addingReportingOverflow(range.length)
        let fullUTF16Count = (fullText as NSString).length
        guard !rangeOverflow,
            let start = UInt32(exactly: range.location),
            let end = UInt32(exactly: rangeEnd),
            let fullLength = UInt32(exactly: fullUTF16Count)
        else {
            clear()
            lastError = .invalidInput
            rejectedEdits += 1
            return .rejected(.invalidInput)
        }

        #if canImport(CMarkDev)
            guard let handle else {
                if rebuild(from: fullText) {
                    return .reparsed
                }
                let error = lastError ?? .invalidInput
                clear()
                lastError = error
                return .rejected(error)
            }
            guard end <= md_document_len_utf16(handle) else {
                clear()
                lastError = .invalidInput
                rejectedEdits += 1
                return .rejected(.invalidInput)
            }

            var bytes = Array(replacement.utf8)
            var errorCode: UInt8 = UInt8(MDPARSE_ERROR_NONE)
            let outcome = bytes.withUnsafeMutableBufferPointer { buffer in
                md_document_replace(
                    handle,
                    start,
                    end,
                    buffer.baseAddress,
                    UInt(buffer.count),
                    &errorCode
                )
            }

            guard outcome == 1 || outcome == 2 else {
                // AppKit has already mutated NSTextStorage, so the old handle
                // and parse carry pre-edit offsets. Clear both so callers
                // enter plain-text fallback and rebuild cleanly on recovery.
                let error = ParseError(ffiCode: errorCode)
                clear()
                lastError = error
                rejectedEdits += 1
                return .rejected(error)
            }

            // The drift check. A mismatch means an edit reached the text view
            // without reaching here; rebuilding is the only safe response.
            if md_document_len_utf16(handle) != fullLength {
                resyncs += 1
                if rebuild(from: fullText) {
                    return .reparsed
                }
                let error = lastError ?? .invalidInput
                clear()
                lastError = error
                return .rejected(error)
            }

            guard let refreshed = MarkdownBridge.document(
                handle, documentLength: Int(fullLength))
            else {
                clear()
                lastError = .invalidInput
                rejectedEdits += 1
                return .rejected(.invalidInput)
            }
            parsed = refreshed
            lastError = nil
            if outcome == 1 {
                shiftedEdits += 1
                return .shifted
            }
            fullReparses += 1
            return .reparsed
        #else
            _ = rebuild(from: fullText)
            return .reparsed
        #endif
    }

    /// Discards the incremental state and parses `text` from scratch.
    @discardableResult
    public func rebuild(
        from text: String,
        extensions newExtensions: MarkdownSyntaxExtensions? = nil
    ) -> Bool {
        let targetExtensions = newExtensions ?? self.extensions
        guard MarkdownReadLimits.acceptedDocumentByteCount(text) != nil else {
            lastError = .sourceTooLarge
            rejectedEdits += 1
            return false
        }
        guard UInt32(exactly: (text as NSString).length) != nil else {
            lastError = .invalidInput
            rejectedEdits += 1
            return false
        }
        #if canImport(CMarkDev)
            var bytes = Array(text.utf8)
            var errorCode: UInt8 = UInt8(MDPARSE_ERROR_NONE)
            var options = MDParseOptions(extensions: targetExtensions.rawValue, _reserved: 0)
            let replacement = withUnsafePointer(to: &options) { optionsPtr in
                bytes.withUnsafeMutableBufferPointer { buffer in
                    md_document_new(
                        buffer.baseAddress, UInt(buffer.count), optionsPtr, &errorCode)
                }
            }
            guard let replacement else {
                lastError = ParseError(ffiCode: errorCode)
                rejectedEdits += 1
                return false
            }
            guard let replacementParse = MarkdownBridge.document(
                replacement, documentLength: (text as NSString).length)
            else {
                md_document_free(replacement)
                lastError = .invalidInput
                rejectedEdits += 1
                return false
            }
            if let handle { md_document_free(handle) }
            handle = replacement
            self.extensions = targetExtensions
            parsed = replacementParse
            lastError = nil
            fullReparses += 1
            return true
        #else
            self.extensions = targetExtensions
            parsed = .empty
            lastError = nil
            return true
        #endif
    }

}
