//
//  RequireCount.swift
//  MarkDevKitTests
//

import XCTest

private struct WrongCount: Error {}

/// Ends the test when `elements` is not `count` long, so what follows can
/// index into it.
///
/// `XCTAssertEqual(x.count, 2)` records the failure and carries on to `x[1]`,
/// which traps: the runner dies, and with it the results of the failing test
/// and any still running beside it.
func requireCount<T>(
    _ elements: [T], _ count: Int, file: StaticString = #filePath, line: UInt = #line
) throws {
    guard elements.count == count else {
        XCTFail("expected \(count) elements, found \(elements.count)", file: file, line: line)
        throw WrongCount()
    }
}
