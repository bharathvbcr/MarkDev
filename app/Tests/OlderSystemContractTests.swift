//
//  OlderSystemContractTests.swift
//  MarkDevKitTests
//
//  MarkDev runs on macOS 15. These hold the source to what macOS 15 can do, on
//  whichever macOS the tests happen to run: the compiler accepts all of it, and
//  only a Mac with that system on it fails.
//

import XCTest

final class OlderSystemContractTests: XCTestCase {

    /// The app's code by file, without comment lines.
    private func appCode() throws -> [(name: String, code: String)] {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        var out: [(String, String)] = []
        for folder in ["MarkDev", "MarkDevKit", "MarkDevQuickLook"] {
            let files = FileManager.default.enumerator(
                at: app.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            for case let file as URL in try XCTUnwrap(files) where file.pathExtension == "swift" {
                let code = try String(contentsOf: file, encoding: .utf8)
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                out.append((file.lastPathComponent, code))
            }
        }
        XCTAssertGreaterThan(out.count, 50, "the app's source was not found")
        return out
    }

    /// macOS 15 answers these flags with `EINVAL`, which failed every open and
    /// save there.
    func testFlagsMacOS15RefusesAreLeftOutThere() throws {
        var calls = 0
        for (name, code) in try appCode() {
            for function in ["Darwin.fstatat(", "Darwin.renameatx_np("] {
                for call in code.components(separatedBy: function).dropFirst() {
                    // As far as the end of the call, or of the closure holding it.
                    let arguments = call.prefix(while: { $0 != "}" })
                    // The two calls that take their flags from their caller, and
                    // any that names such a flag itself.
                    guard arguments.contains("RESOLVE_BENEATH") || arguments.contains("$3")
                    else { continue }
                    calls += 1
                    XCTAssertTrue(
                        arguments.contains("KernelFileFlags."),
                        "\(name) passes \(function)…) flags macOS 15 may refuse: \(arguments)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(calls, 3, "the calls this checks were not found")
    }

    /// Swift runs an isolated `deinit` through a shim before macOS 26, and on
    /// macOS 15 that shim aborts the process.
    func testNoDeinitIsIsolated() throws {
        for (name, code) in try appCode() {
            XCTAssertFalse(code.contains("isolated deinit"), "\(name) has an isolated deinit")
        }
    }
}
