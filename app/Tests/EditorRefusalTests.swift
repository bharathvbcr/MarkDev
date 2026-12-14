//
//  EditorRefusalTests.swift
//  MarkDevKitTests
//
//  A document the editor refuses must not look like a document that is empty.
//
//  `setMarkdown` returns `Bool` and every caller discarded it, so a refusal
//  left a blank page and nothing else: no alert, no log line, no counter. The
//  `editor` subsystem had no diagnostic codes at all, which meant the single
//  failure a reader cannot miss was the one failure the support export could
//  not explain. Worse, `updateNSView` pushes text in whenever it differs from
//  the view's — and a refused document never becomes the view's — so the
//  condition stayed true and SwiftUI re-attempted the same rejected parse on
//  every update pass for the life of the window.
//

import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import MarkDevKit

private struct RefusalClock: DiagnosticClock {
    func millisecondsSince1970() -> Int64 { 1_700_000_000_000 }
    func uptimeNanoseconds() -> UInt64 { 1 }
}

private actor RecordingSink: DiagnosticSink {
    private(set) var codes: [String] = []
    private(set) var byteCounts: [DiagnosticMetadataValue] = []

    func write(_ record: DiagnosticRecord) async throws {
        codes.append(record.event.code.rawValue)
        if let bytes = record.event.metadata[.byteCount] {
            byteCounts.append(bytes)
        }
    }
}

@MainActor
final class EditorRefusalTests: XCTestCase {

    private func editor(_ emitter: DiagnosticsEmitter) -> MarkdownTextView {
        let view = MarkdownTextView.make()
        view.diagnostics = emitter
        view.frame = NSRect(x: 0, y: 0, width: 480, height: 400)
        return view
    }

    private func harness() -> (DiagnosticsEmitter, RecordingSink) {
        let sink = RecordingSink()
        let center = DiagnosticsCenter(sinks: [sink], clock: RefusalClock())
        return (DiagnosticsEmitter(center: center), sink)
    }

    func testARefusedDocumentIsRecordedRatherThanSilentlyBlank() async {
        let (emitter, sink) = harness()
        let view = editor(emitter)

        // Documents exceeding the 16 MiB cap remain hard-refused before reaching
        // NSTextStorage, and read-only surfaces with fallback disabled still
        // refuse NUL bytes.
        view.allowsPlainTextFallback = false
        XCTAssertFalse(view.setMarkdown("before\0after"))
        XCTAssertEqual(view.markdown, "", "a refusal must not commit half a document")

        await emitter.flush()
        let codes = await sink.codes
        XCTAssertEqual(
            codes, ["editor.document.rejected"],
            "a blank page with no diagnostic is indistinguishable from an empty note")
    }

    func testAnAcceptedDocumentRecordsNothing() async {
        let (emitter, sink) = harness()
        let view = editor(emitter)

        XCTAssertTrue(view.setMarkdown("# Title\n\n- one\n- two\n"))
        XCTAssertEqual(view.markdown, "# Title\n\n- one\n- two\n")
        XCTAssertFalse(view.isInPlainTextFallback)
        XCTAssertNil(view.fallbackError)

        await emitter.flush()
        let codes = await sink.codes
        XCTAssertTrue(codes.isEmpty, "an ordinary note must not log an error: \(codes)")
    }

    func testTheRefusalCarriesTheSizeThatSeparatesItsTwoCauses() async {
        let (emitter, sink) = harness()
        let view = editor(emitter)

        let oversized = String(repeating: "x", count: MarkdownReadLimits.maximumDocumentBytes + 1)
        XCTAssertFalse(view.setMarkdown(oversized))
        XCTAssertEqual(view.markdown, "")
        XCTAssertFalse(view.isInPlainTextFallback)

        await emitter.flush()
        let counts = await sink.byteCounts
        XCTAssertEqual(
            counts, [.integer(Int64(MarkdownReadLimits.maximumDocumentBytes + 1))],
            "without the size, 'too large' and 'not text' are the same log line")
    }

    /// Every refusal is reported, because each one is a document lost.
    ///
    /// The emitter is the only thing that de-duplicates, and it does not — so
    /// a caller that retries in a loop would flood the ring and evict the
    /// events explaining *why*. That is what the SwiftUI bridge's
    /// `refusedText` exists to prevent, one layer up.
    func testEachDistinctRefusalIsRecordedOnce() async {
        let (emitter, sink) = harness()
        let view = editor(emitter)
        view.allowsPlainTextFallback = false

        XCTAssertFalse(view.setMarkdown("first\0doc"))
        XCTAssertFalse(view.setMarkdown("second\0doc"))

        await emitter.flush()
        let codes = await sink.codes
        XCTAssertEqual(codes.count, 2)
    }

    /// The view stays usable: a refusal is not a wedged editor.
    func testAnOrdinaryDocumentStillOpensAfterARefusal() async {
        let (emitter, _) = harness()
        let view = editor(emitter)
        view.allowsPlainTextFallback = false

        XCTAssertFalse(view.setMarkdown("bad\0doc"))
        XCTAssertTrue(view.setMarkdown("# Recovered\n\nbody\n"))
        XCTAssertEqual(view.markdown, "# Recovered\n\nbody\n")
    }

    // MARK: - Plain-text fallback and automatic recovery

    func testDeeplyNestedAndNulDocumentsOpenInPlainTextFallback() {
        let (emitter, _) = harness()
        let view = editor(emitter)
        var observed: [ParseError?] = []
        view.onFallbackStateChanged = { observed.append($0) }

        let deep = String(repeating: "> ", count: 260) + "deep"
        XCTAssertTrue(view.setMarkdown(deep))
        XCTAssertEqual(view.markdown, deep)
        XCTAssertTrue(view.isInPlainTextFallback)
        XCTAssertEqual(view.fallbackError, .tooDeep)
        XCTAssertEqual(view.parsed, .empty)

        XCTAssertTrue(view.setMarkdown("before\0after"))
        XCTAssertEqual(view.markdown, "before\0after")
        XCTAssertTrue(view.isInPlainTextFallback)
        XCTAssertEqual(view.fallbackError, .interiorNul)
        XCTAssertEqual(view.parsed, .empty)

        XCTAssertTrue(view.setMarkdown("# Clean\n\nProse"))
        XCTAssertFalse(view.isInPlainTextFallback)
        XCTAssertNil(view.fallbackError)
        XCTAssertTrue(view.parsed.blocks.contains { $0.kind == .heading })
        XCTAssertEqual(observed, [.tooDeep, .interiorNul, nil])
    }

    func testMidEditLimitHitEntersPlainTextFallbackAndRecoversAutomatically() async throws {
        let (emitter, _) = harness()
        let view = editor(emitter)

        XCTAssertTrue(view.setMarkdown("# Title\n\nBody"))
        XCTAssertFalse(view.isInPlainTextFallback)
        XCTAssertTrue(view.parsed.blocks.contains { $0.kind == .heading })

        // Simulate pasting a NUL byte mid-edit into NSTextStorage.
        let insertLocation = 9
        view.textStorage?.replaceCharacters(
            in: NSRange(location: insertLocation, length: 0), with: "\0")
        view.reparse(
            edit: TextEdit(
                range: NSRange(location: insertLocation, length: 1),
                delta: 1,
                replacement: "\0"))

        XCTAssertTrue(view.isInPlainTextFallback)
        XCTAssertEqual(view.fallbackError, .interiorNul)
        XCTAssertEqual(view.parsed, .empty)
        XCTAssertEqual(view.markdown, "# Title\n\n\0Body")

        // Delete the NUL byte and verify live preview resumes automatically.
        view.textStorage?.replaceCharacters(
            in: NSRange(location: insertLocation, length: 1), with: "")
        view.reparse(
            edit: TextEdit(
                range: NSRange(location: insertLocation, length: 0),
                delta: -1,
                replacement: ""))
        // Recovery is attempted once typing pauses, not on the keystroke.
        try await settle(view)

        XCTAssertFalse(view.isInPlainTextFallback)
        XCTAssertNil(view.fallbackError)
        XCTAssertEqual(view.markdown, "# Title\n\nBody")
        XCTAssertTrue(view.parsed.blocks.contains { $0.kind == .heading })
    }

    func testOversizedBase64ImageOpensInLivePreviewWithoutFallback() {
        let (emitter, _) = harness()
        let view = editor(emitter)

        let payload = String(repeating: "A", count: 50_000)
        let source = "# Heading\n\n![inline](data:image/png;base64,\(payload))\n\n**Bold** prose.\n"

        XCTAssertTrue(view.setMarkdown(source))
        XCTAssertEqual(view.markdown, source)
        XCTAssertFalse(view.isInPlainTextFallback)
        XCTAssertNil(view.fallbackError)
        XCTAssertTrue(view.parsed.blocks.contains { $0.kind == .heading })
        XCTAssertTrue(view.parsed.spans.contains { $0.kind == .strong })
        let imageSpan = view.parsed.spans.first { $0.kind == .image }
        XCTAssertEqual(imageSpan?.data, StyleSpan.noInfo)
        if let imageSpan {
            XCTAssertNil(view.parsed.target(for: imageSpan))
        }
    }

    /// Waits for the editor's deferred work, including a pending fallback
    /// recovery, which waits out `fallbackRecoveryDelay` by design.
    private func settle(_ view: MarkdownTextView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !view.hasSettledAfterTextChanges, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(view.hasSettledAfterTextChanges, "the editor never settled")
    }

    /// Restyling is scoped, in fallback as everywhere else. Every keystroke
    /// used to parse the whole note again and, still refused, set attributes
    /// over the entire buffer and invalidate every fragment in it.
    func testAKeystrokeInPlainTextFallbackRestylesItsLineNotTheDocument() async throws {
        let (emitter, _) = harness()
        let view = editor(emitter)
        let body = (0..<200).map { "line \($0) of a long note" }.joined(separator: "\n")
        XCTAssertTrue(view.setMarkdown("before\0after\n" + body))
        XCTAssertTrue(view.isInPlainTextFallback)
        XCTAssertNil(view.lastRestyleScope, "entering fallback styles the whole buffer, once")

        let at = (view.markdown as NSString).range(of: "line 100 ").location
        view.textStorage?.replaceCharacters(in: NSRange(location: at, length: 0), with: "x")
        view.reparse(
            edit: TextEdit(range: NSRange(location: at, length: 1), delta: 1, replacement: "x"))

        let scope = try XCTUnwrap(
            view.lastRestyleScope, "a keystroke in fallback must not restyle the whole buffer")
        XCTAssertTrue(NSLocationInRange(at, scope))
        XCTAssertLessThanOrEqual(
            scope.length, ("xline 100 of a long note\n" as NSString).length,
            "the keystroke's own line, and nothing else")
        let font = view.textStorage?.attribute(.font, at: at, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font, view.theme.monoFont, "what was typed is plain text like the rest")

        // The recovery attempt runs once typing pauses; still refused, it
        // repaints nothing.
        try await settle(view)
        XCTAssertTrue(view.isInPlainTextFallback)
        XCTAssertEqual(view.fallbackError, .interiorNul)
        XCTAssertEqual(view.lastRestyleScope, scope)
    }

    /// With no parse, Return and Tab cannot tell a list from a fence that
    /// merely contains `- `, so in fallback they are plain keys.
    func testStructuralKeysAreInertInPlainTextFallback() throws {
        let (emitter, _) = harness()
        let view = editor(emitter)
        let doc = "```\n- item\n```\n\0"
        XCTAssertTrue(view.setMarkdown(doc))
        XCTAssertTrue(view.isInPlainTextFallback)

        let item = (view.markdown as NSString).range(of: "- item")
        view.setSelectedRange(NSRange(location: NSMaxRange(item), length: 0))
        view.insertNewline(nil)
        XCTAssertEqual(
            view.markdown, "```\n- item\n\n```\n\0",
            "Return inside a fence must not continue a list")

        view.setSelectedRange(NSRange(location: item.location + 2, length: 0))
        view.insertTab(nil)
        XCTAssertEqual(
            view.markdown, "```\n- \titem\n\n```\n\0",
            "Tab inside a fence must not indent it as a list item")
    }

    /// The refusal alert names its reason. It used to say "exceeds MarkDev's
    /// 16 MiB editing limit" for every refusal, including a three-byte note
    /// refused for a NUL.
    func testTheRefusalAlertNamesItsReason() {
        let (emitter, _) = harness()
        let view = editor(emitter)
        view.allowsPlainTextFallback = false
        let coordinator = coordinator()
        var messages: [String] = []
        coordinator.onDocumentRejected = { messages.append($0) }

        coordinator.push("before\0after", into: view)
        XCTAssertEqual(view.lastRefusal, .interiorNul)
        coordinator.push(
            String(repeating: "x", count: MarkdownReadLimits.maximumDocumentBytes + 1),
            into: view)
        XCTAssertEqual(view.lastRefusal, .sourceTooLarge)

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first, ParseError.interiorNul.documentRefusalMessage)
        XCTAssertFalse(messages.first?.contains("16 MiB") ?? true)
        XCTAssertEqual(messages.last, ParseError.sourceTooLarge.documentRefusalMessage)
        XCTAssertTrue(messages.last?.contains("16 MiB") ?? false)

        let reasons: [ParseError] = [
            .sourceTooLarge, .tooManyEvents, .tooDeep, .tooManyRecords, .tooManyStrings,
            .stringTooLong, .tooManyStringBytes, .interiorNul, .invalidInput,
        ]
        XCTAssertEqual(
            Set(reasons.map(\.documentRefusalMessage)).count, reasons.count,
            "each reason has its own wording")
        for reason in reasons where reason != .sourceTooLarge {
            XCTAssertFalse(reason.documentRefusalMessage.contains("16 MiB"), "\(reason)")
        }

        coordinator.push("# Fine\n", into: view)
        XCTAssertNil(view.lastRefusal)
        XCTAssertEqual(messages.count, 2)
    }

    // MARK: - The retry the bridge must not make

    private func coordinator() -> MarkdownEditorView.Coordinator {
        var text = ""
        return MarkdownEditorView.Coordinator(
            text: Binding(get: { text }, set: { text = $0 }), onParse: nil)
    }

    func testARefusedDocumentIsNotPushedAgainOnEveryUpdatePass() {
        let coordinator = coordinator()
        let refused = "before\0after"

        // First pass: the view holds nothing, so the document is offered.
        XCTAssertTrue(coordinator.shouldPush(refused, currentlyShowing: ""))
        coordinator.recordPush(of: refused, accepted: false)

        // The view still holds nothing, so the naive condition — "the text
        // differs from what is shown" — is still true, and stays true forever.
        // SwiftUI calls `updateNSView` on every state change, so this is an
        // unbounded loop of full parse attempts, not a one-off.
        XCTAssertFalse(
            coordinator.shouldPush(refused, currentlyShowing: ""),
            "a document already refused must not be re-attempted every update pass")
    }

    func testADifferentDocumentIsStillTriedAfterARefusal() {
        let coordinator = coordinator()
        coordinator.recordPush(of: "bad\0doc", accepted: false)

        XCTAssertTrue(
            coordinator.shouldPush("# A real note\n", currentlyShowing: ""),
            "refusing one document must not wedge the editor against all others")
    }

    func testEditingTheRefusedDocumentClearsTheRefusal() {
        let coordinator = coordinator()
        let refused = "bad\0doc"
        coordinator.recordPush(of: refused, accepted: false)

        // The reader repairs the file and reopens it: same pane, new bytes.
        let repaired = "bad doc"
        XCTAssertTrue(coordinator.shouldPush(repaired, currentlyShowing: ""))
        coordinator.recordPush(of: repaired, accepted: true)

        // Accepted, so nothing is being suppressed any more — and the view now
        // holds it, which is what stops the push this time.
        XCTAssertFalse(coordinator.shouldPush(repaired, currentlyShowing: repaired))
        XCTAssertTrue(coordinator.shouldPush(refused, currentlyShowing: repaired))
    }

    func testAnAcceptedDocumentIsPushedOnlyUntilTheViewHoldsIt() {
        let coordinator = coordinator()
        let note = "# Title\n"

        XCTAssertTrue(coordinator.shouldPush(note, currentlyShowing: ""))
        coordinator.recordPush(of: note, accepted: true)
        XCTAssertFalse(coordinator.shouldPush(note, currentlyShowing: note))
    }
}
