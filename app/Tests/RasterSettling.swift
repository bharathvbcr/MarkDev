//
//  RasterSettling.swift
//  MarkDevKitTests
//

import XCTest

@testable import MarkDevKit

@MainActor
extension MarkdownTextView {
    /// Waits until no fragment is still waiting on `RasterLane`.
    ///
    /// A diagram or a vector that is not cached reserves a band and is drawn
    /// off the main actor, so a test that lays a view out and inspects it at
    /// once sees the reservation, not the picture — or, for a diagram that
    /// cannot render, no failure yet. Tests about what a finished picture
    /// looks like have to wait for it to arrive, the way the reader does.
    func settleRasters(
        timeout: Duration = .seconds(20),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while let manager = textLayoutManager {
            manager.ensureLayout(for: manager.documentRange)
            var pending = false
            manager.enumerateTextLayoutFragments(
                from: manager.documentRange.location, options: [.ensuresLayout]
            ) { fragment in
                if let fragment = fragment as? MarkdownLayoutFragment, fragment.renderPending {
                    pending = true
                    return false
                }
                return true
            }
            guard pending else { return }
            guard clock.now < deadline else {
                XCTFail("rasters still pending after \(timeout)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Waits until all asynchronous inline-math rasterisation tasks have
    /// finished applying or been cancelled.
    func settleInlineMath(
        timeout: Duration = .seconds(10),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while hasPendingInlineMathRasters {
            guard clock.now < deadline else {
                XCTFail(
                    "inline math rasters still pending after \(timeout)",
                    file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
