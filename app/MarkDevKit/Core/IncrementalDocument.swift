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
///
/// # Concurrency
///
/// Ownership of the underlying Rust `OpaquePointer` handle lives inside a
/// dedicated serial background `DispatchQueue` (`HandleBox`). Synchronous
/// methods serialize through that queue for deterministic callers and Quick
/// Look, while ``enqueueRebuild(from:extensions:)`` and
/// ``enqueueApply(range:replacement:fullText:)`` execute FFI work off
/// `@MainActor` without ever touching the handle concurrently from two
/// threads, in the order the calls were made.
public final class IncrementalDocument: @unchecked Sendable {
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

    /// Immutable, `Sendable` snapshot of the document's parse state and counters.
    public struct Snapshot: Equatable, Sendable {
        public let parsed: ParsedDocument
        public let lastError: ParseError?
        public let extensions: MarkdownSyntaxExtensions
        public let shiftedEdits: Int
        public let fullReparses: Int
        public let resyncs: Int
        public let rejectedEdits: Int
    }

    /// Serializes all access to the Rust `OpaquePointer` handle and counters so
    /// FFI calls never run concurrently on the same handle and are freed cleanly
    /// on deinit even when an async task is cancelled.
    private final class HandleBox: @unchecked Sendable {
        private let queue = DispatchQueue(
            label: "dev.markdev.incremental-document",
            qos: .userInitiated
        )

        private var parsed: ParsedDocument = .empty
        private var lastError: ParseError?
        private var shiftedEdits = 0
        private var fullReparses = 0
        private var resyncs = 0
        private var rejectedEdits = 0
        private var extensions: MarkdownSyntaxExtensions

        #if canImport(CMarkDev)
            private var handle: OpaquePointer?
        #endif

        init(extensions: MarkdownSyntaxExtensions) {
            self.extensions = extensions
        }

        deinit {
            #if canImport(CMarkDev)
                if let handle { md_document_free(handle) }
            #endif
        }

        private func snapshotLocked() -> Snapshot {
            Snapshot(
                parsed: parsed,
                lastError: lastError,
                extensions: extensions,
                shiftedEdits: shiftedEdits,
                fullReparses: fullReparses,
                resyncs: resyncs,
                rejectedEdits: rejectedEdits
            )
        }

        private func clearLocked() {
            #if canImport(CMarkDev)
                if let handle {
                    md_document_free(handle)
                    self.handle = nil
                }
            #endif
            parsed = .empty
        }

        private func applyLocked(
            range: NSRange,
            replacement: String,
            fullText: String
        ) -> ApplyOutcome {
            guard MarkdownReadLimits.acceptedDocumentByteCount(fullText) != nil,
                MarkdownReadLimits.acceptedDocumentByteCount(replacement) != nil
            else {
                clearLocked()
                lastError = .sourceTooLarge
                rejectedEdits += 1
                return .rejected(.sourceTooLarge)
            }
            guard range.location >= 0, range.length >= 0 else {
                clearLocked()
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
                clearLocked()
                lastError = .invalidInput
                rejectedEdits += 1
                return .rejected(.invalidInput)
            }

            #if canImport(CMarkDev)
                guard let handle else {
                    if rebuildLocked(from: fullText, extensions: nil) {
                        return .reparsed
                    }
                    let error = lastError ?? .invalidInput
                    clearLocked()
                    lastError = error
                    return .rejected(error)
                }
                guard end <= md_document_len_utf16(handle) else {
                    clearLocked()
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
                    clearLocked()
                    lastError = error
                    rejectedEdits += 1
                    return .rejected(error)
                }

                // The drift check. A mismatch means an edit reached the text view
                // without reaching here; rebuilding is the only safe response.
                if md_document_len_utf16(handle) != fullLength {
                    resyncs += 1
                    if rebuildLocked(from: fullText, extensions: nil) {
                        return .reparsed
                    }
                    let error = lastError ?? .invalidInput
                    clearLocked()
                    lastError = error
                    return .rejected(error)
                }

                guard let refreshed = MarkdownBridge.document(
                    handle, documentLength: Int(fullLength))
                else {
                    clearLocked()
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
                _ = rebuildLocked(from: fullText, extensions: nil)
                return .reparsed
            #endif
        }

        private func rebuildLocked(
            from text: String,
            extensions newExtensions: MarkdownSyntaxExtensions?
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

        func snapshot() -> Snapshot {
            queue.sync { snapshotLocked() }
        }

        func clear() {
            queue.sync { clearLocked() }
        }

        func apply(range: NSRange, replacement: String, fullText: String) -> ApplyOutcome {
            queue.sync { applyLocked(range: range, replacement: replacement, fullText: fullText) }
        }

        func rebuild(from text: String, extensions newExtensions: MarkdownSyntaxExtensions?) -> Bool {
            queue.sync { rebuildLocked(from: text, extensions: newExtensions) }
        }

        func clearAsync() async -> Snapshot {
            await withCheckedContinuation { continuation in
                queue.async {
                    self.clearLocked()
                    continuation.resume(returning: self.snapshotLocked())
                }
            }
        }

        func enqueueApply(
            range: NSRange,
            replacement: String,
            fullText: String
        ) -> QueuedParse<(outcome: ApplyOutcome, snapshot: Snapshot)> {
            QueuedParse(on: queue) {
                let outcome = self.applyLocked(
                    range: range,
                    replacement: replacement,
                    fullText: fullText
                )
                return (outcome, self.snapshotLocked())
            }
        }

        func enqueueRebuild(
            from text: String,
            extensions newExtensions: MarkdownSyntaxExtensions?
        ) -> QueuedParse<(rebuilt: Bool, snapshot: Snapshot)> {
            QueuedParse(on: queue) {
                let rebuilt = self.rebuildLocked(from: text, extensions: newExtensions)
                return (rebuilt, self.snapshotLocked())
            }
        }
    }

    /// Work the parser has been given and may not have done yet.
    ///
    /// It has its place in the parser's queue from the moment it is created.
    /// An edit only makes sense after the ones before it, and a task that asked
    /// for it later, from whichever thread it woke on, could be overtaken.
    public final class QueuedParse<Value: Sendable>: @unchecked Sendable {
        private let queue: DispatchQueue
        /// Read and written on `queue` alone, which is what makes this sendable.
        private var result: Value?

        fileprivate init(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Value) {
            self.queue = queue
            queue.async { self.result = work() }
        }

        /// The result. `queue` is serial and the work went in first, so anything
        /// queued from here on finds it done.
        private var finished: Value {
            guard let result else { preconditionFailure("the parse queue is not serial") }
            return result
        }

        /// The result, once the parser has it.
        public var value: Value {
            get async {
                await withCheckedContinuation { continuation in
                    queue.async { continuation.resume(returning: self.finished) }
                }
            }
        }

        /// Blocks until the parser has the result.
        public func wait() -> Value {
            queue.sync { finished }
        }
    }

    private let box: HandleBox

    /// Atomic snapshot of parse state and incremental statistics.
    public var snapshot: Snapshot { box.snapshot() }

    /// The current parse.
    public var parsed: ParsedDocument { box.snapshot().parsed }

    /// The error reported by the most recent rejected ``apply`` or ``rebuild``,
    /// or `nil` when the last operation succeeded.
    public var lastError: ParseError? { box.snapshot().lastError }

    /// Number of edits that avoided a reparse entirely, for diagnostics.
    public var shiftedEdits: Int { box.snapshot().shiftedEdits }
    /// Number of edits that required a full reparse.
    public var fullReparses: Int { box.snapshot().fullReparses }
    /// Number of times the Rust and Swift copies drifted and were resynced.
    public var resyncs: Int { box.snapshot().resyncs }
    /// Edits refused before crossing the FFI boundary or rejected by the parser.
    public var rejectedEdits: Int { box.snapshot().rejectedEdits }

    /// The syntax extensions currently active for parsing and incremental reparsing.
    public var extensions: MarkdownSyntaxExtensions { box.snapshot().extensions }

    public init(text: String, extensions: MarkdownSyntaxExtensions = .obsidianVault) {
        self.box = HandleBox(extensions: extensions)
        _ = box.rebuild(from: text, extensions: extensions)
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

    /// Drops the Rust incremental handle and resets ``parsed`` to ``ParsedDocument/empty``.
    public func clear() {
        box.clear()
    }

    /// Drops the Rust incremental handle off the caller's actor.
    public func clearAsync() async -> Snapshot {
        await box.clearAsync()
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
        box.apply(range: range, replacement: replacement, fullText: fullText)
    }

    /// Hands an edit to the dedicated background serial queue, keeping heavy
    /// non-shifted reparses off `@MainActor`. Edits are applied in the order
    /// they are handed over, whether or not anything waits for them.
    public func enqueueApply(
        range: NSRange,
        replacement: String,
        fullText: String
    ) -> QueuedParse<(outcome: ApplyOutcome, snapshot: Snapshot)> {
        box.enqueueApply(range: range, replacement: replacement, fullText: fullText)
    }

    /// ``enqueueApply(range:replacement:fullText:)``, and waits for it.
    public func applyAsync(
        range: NSRange,
        replacement: String,
        fullText: String
    ) async -> (outcome: ApplyOutcome, snapshot: Snapshot) {
        await enqueueApply(range: range, replacement: replacement, fullText: fullText).value
    }

    /// Discards the incremental state and parses `text` from scratch.
    @discardableResult
    public func rebuild(
        from text: String,
        extensions newExtensions: MarkdownSyntaxExtensions? = nil
    ) -> Bool {
        box.rebuild(from: text, extensions: newExtensions)
    }

    /// Hands a parse of `text` from scratch to the dedicated background serial
    /// queue, off `@MainActor`.
    public func enqueueRebuild(
        from text: String,
        extensions newExtensions: MarkdownSyntaxExtensions? = nil
    ) -> QueuedParse<(rebuilt: Bool, snapshot: Snapshot)> {
        box.enqueueRebuild(from: text, extensions: newExtensions)
    }

    /// ``enqueueRebuild(from:extensions:)``, and waits for it.
    public func rebuildAsync(
        from text: String,
        extensions newExtensions: MarkdownSyntaxExtensions? = nil
    ) async -> (rebuilt: Bool, snapshot: Snapshot) {
        await enqueueRebuild(from: text, extensions: newExtensions).value
    }
}
