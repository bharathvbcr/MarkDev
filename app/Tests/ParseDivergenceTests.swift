//
//  ParseDivergenceTests.swift
//  MarkDevKitTests
//
//  How much of a document one edit makes stale, asked of the two parses.
//
//  `EditedDocumentMatchesFreshTests` proves that what is restyled is enough.
//  These prove that it is not much more than that, and pin the cases where a
//  narrow answer would be wrong.
//

import Foundation
import XCTest

@testable import MarkDevKit

final class ParseDivergenceTests: XCTestCase {
    /// The scope an edit gives, and the text after it.
    private func edit(
        _ source: String, replacing needle: String, with replacement: String,
        tableIsSource: Bool = false
    ) -> (scope: NSRange, text: NSString) {
        let before = source as NSString
        let target = before.range(of: needle)
        XCTAssertNotEqual(target.location, NSNotFound, "the fixture has no \(needle)")
        let after = before.replacingCharacters(in: target, with: replacement) as NSString
        let old = ParsedDocument.parse(source)
        let new = ParsedDocument.parse(after as String)
        let length = (replacement as NSString).length
        let scope = ParseDivergence.restyleScope(
            from: old, to: new,
            renderedBefore: RenderedBlocks(document: old, text: before),
            renderedAfter: RenderedBlocks(document: new, text: after),
            showsSource: { _ in tableIsSource },
            edited: NSRange(location: target.location, length: length),
            delta: length - target.length, documentLength: after.length, depth: .reparsed)
        return (scope, after)
    }

    private static let table = "| a | b |\n|---|---|\n| one | two |\n| three | four |\n| five | six |"

    private static func tail(_ sections: Int) -> String {
        (0..<sections).map {
            "## Section \($0)\n\nSome **bold** and `code`.\n\n- item\n- [link](x.md)\n\n\(table)\n"
        }.joined(separator: "\n")
    }

    func testAddingOrRemovingABlockDoesNotReachTheBlocksAfterIt() {
        for sections in [2, 40] {
            let source = "Opening **words**.\n\nSecond.\n\n" + Self.tail(sections)
            for (needle, replacement) in [
                ("Second.", "New one.\n\nSecond."), ("Second.\n\n", ""),
                ("Second.", "- a\n- b\n\nSecond."), ("Second.", "# Second."),
            ] {
                let (scope, text) = edit(source, replacing: needle, with: replacement)
                // What was removed is covered where it was and where it would be
                // now, so a deletion reaches as far again as it was long.
                let removed = max(0, (needle as NSString).length - (replacement as NSString).length)
                XCTAssertLessThanOrEqual(
                    NSMaxRange(scope), text.range(of: "## Section 0").location + removed,
                    "\(needle.debugDescription) to \(replacement.debugDescription) with "
                        + "\(sections) sections after it reached \(scope)")
            }
        }
    }

    func testALetterInATableShownAsSourceStaysInItsRow() {
        for (needle, replacement) in [("three", "threex"), ("three |", "threex |"), ("four", "")] {
            let (scope, text) = edit(
                Self.tail(3), replacing: needle, with: replacement, tableIsSource: true)
            // The first table's own row, and the length of a deletion around it.
            let removed = max(0, (needle as NSString).length - (replacement as NSString).length)
            let row = text.lineRange(for: text.range(of: "| three"))
            let limit = NSRange(
                location: row.location - removed, length: row.length + removed * 2)
            XCTAssertEqual(
                NSUnionRange(limit, scope), limit, "\(needle) restyled \(scope), beyond \(limit)")
        }
    }

    func testATableThatIsDrawnRestylesWhole() throws {
        let (scope, text) = edit(Self.tail(1), replacing: "three", with: "a wider third")
        let table = try XCTUnwrap(ParsedDocument.parse(text as String).tables.first)
        XCTAssertEqual(NSUnionRange(scope, table.range), scope, "every row shares its columns")
    }

    func testARowAddedToATableRestylesItWhole() throws {
        let (scope, text) = edit(
            Self.tail(1), replacing: "| five | six |", with: "| five | six |\n| 7 | 8 |",
            tableIsSource: true)
        let table = try XCTUnwrap(ParsedDocument.parse(text as String).tables.first)
        XCTAssertEqual(
            NSUnionRange(scope, table.range), scope, "the row above is no longer the last one")
    }

    func testANewAlignmentReachesEveryRow() throws {
        let (scope, text) = edit(
            Self.tail(1), replacing: "|---|---|", with: "|---|--:|", tableIsSource: true)
        XCTAssertGreaterThanOrEqual(NSMaxRange(scope), NSMaxRange(text.range(of: "| five | six")))
    }

    /// Reveal is decided per block, so a marker that moved to another block may
    /// have to appear or disappear although it stands where it stood.
    func testAMarkerThatChangedItsBlockIsStale() {
        func document(owner: Int, extra: Bool) -> ParsedDocument {
            func block(_ location: Int) -> BlockDescriptor {
                BlockDescriptor(
                    range: NSRange(location: location, length: 5), kind: .paragraph, depth: 0,
                    data: 0, info: nil)
            }
            return ParsedDocument(
                spans: [],
                markers: [SyntaxMarker(range: NSRange(location: 40, length: 1), block: owner)],
                blocks: extra ? [block(0), block(10), block(20), block(30)]
                    : [block(0), block(20), block(30)])
        }
        func scope(owner: Int) -> NSRange {
            ParseDivergence.restyleScope(
                from: document(owner: 2, extra: false), to: document(owner: owner, extra: true),
                edited: NSRange(location: 10, length: 5), delta: 0, documentLength: 50,
                depth: .reparsed)
        }
        XCTAssertLessThan(NSMaxRange(scope(owner: 3)), 40, "renumbered, and the same block")
        XCTAssertGreaterThan(NSMaxRange(scope(owner: 2)), 40, "another block's marker now")
    }
}
