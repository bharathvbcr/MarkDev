//
//  AsyncReparseTests.swift
//  MarkDevKitTests
//
//  Verifies off-@MainActor reparsing for large documents, generation-token
//  cancellation of superseded parses, and preservation of the synchronous
//  inert prose `.shifted` fast path.
//

import AppKit
import XCTest

@testable import MarkDevKit

@MainActor
final class AsyncReparseTests: XCTestCase {
    private static func tableHeavyDocument(lines: Int) -> String {
        var out: [String] = []
        out.reserveCapacity(lines)
        var i = 0
        while out.count < lines {
            out.append("## Section \(i)")
            out.append("")
            out.append("| Column A | Column B | Column C |")
            out.append("| --- | :---: | ---: |")
            out.append("| row \(i) | `code_\(i)` | **value** |")
            out.append("- [ ] task \(i)")
            out.append("  - nested item \(i)")
            out.append("")
            i += 1
        }
        return out.prefix(lines).joined(separator: "\n")
    }

    func testLargeDocumentSetMarkdownParsesAsynchronouslyAndPopulatesParsedBlocks() async {
        let view = MarkdownTextView.make()
        let large = Self.tableHeavyDocument(lines: 10_000)
        XCTAssertGreaterThanOrEqual(large.utf8.count, MarkdownTextView.asyncReparseByteThreshold)

        XCTAssertTrue(view.setMarkdown(large))
        XCTAssertEqual(view.markdown, large, "plain text must be immediately visible in storage")
        XCTAssertFalse(
            view.hasSettledAfterTextChanges,
            "large setMarkdown must schedule an off-@MainActor rebuild rather than blocking synchronously")

        await view.waitForPendingParse()
        XCTAssertTrue(view.hasSettledAfterTextChanges)
        XCTAssertFalse(view.parsed.blocks.isEmpty)
        XCTAssertFalse(view.parsed.tables.isEmpty)
    }

    func testSupersededAsyncGenerationsAreDiscardedCleanly() async {
        let view = MarkdownTextView.make()
        let first = Self.tableHeavyDocument(lines: 10_000)
        let second = "# Final Replacement\n\nShort note."

        var observedHeadings: [Int] = []
        view.onParse = { doc in
            observedHeadings.append(doc.blocks.filter { $0.kind == .heading }.count)
        }

        XCTAssertTrue(view.setMarkdown(first))
        // Immediately replace before the first large background parse finishes.
        XCTAssertTrue(view.setMarkdown(second))
        await view.waitForPendingParse()

        XCTAssertEqual(view.markdown, second)
        XCTAssertEqual(
            view.parsed.blocks.filter { $0.kind == .heading }.count, 1,
            "stale generation from the 10k-line document must not overwrite the newer parse")
        XCTAssertEqual(observedHeadings.last, 1)
    }

    func testStructuralEditOnLargeDocumentRunsOffMainActorAndRestylesScopedRange() async throws {
        let view = MarkdownTextView.make()
        let large = Self.tableHeavyDocument(lines: 10_000)
        XCTAssertTrue(view.setMarkdown(large))
        await view.waitForPendingParse()

        // Insert a pipe character at offset 0 (structural edit).
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.insertText("|", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertFalse(
            view.hasSettledAfterTextChanges,
            "structural edit in a large document must schedule an off-@MainActor reparse")

        await view.waitForPendingParse()
        XCTAssertTrue(view.hasSettledAfterTextChanges)
        XCTAssertTrue(view.markdown.hasPrefix("|## Section 0"))
        let scope = try XCTUnwrap(view.lastRestyleScope)
        XCTAssertLessThan(scope.length, (view.markdown as NSString).length / 10)
    }

    func testIncrementalDocumentAsyncRebuildAndApplyAreThreadSafe() async {
        let doc = IncrementalDocument(text: "")
        let large = Self.tableHeavyDocument(lines: 4_000)
        let (rebuilt, snap1) = await doc.rebuildAsync(from: large)
        XCTAssertTrue(rebuilt)
        XCTAssertFalse(snap1.parsed.tables.isEmpty)

        let updated = "| " + large
        let (outcome, snap2) = await doc.applyAsync(
            range: NSRange(location: 0, length: 0),
            replacement: "| ",
            fullText: updated
        )
        XCTAssertEqual(outcome, .reparsed)
        XCTAssertNil(snap2.lastError)
        XCTAssertGreaterThan(snap2.fullReparses, snap1.fullReparses)
    }
}
