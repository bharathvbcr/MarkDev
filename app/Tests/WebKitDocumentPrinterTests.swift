//
//  WebKitDocumentPrinterTests.swift
//  MarkDevKitTests
//
//  The PDF the Export Studio writes, read back as a PDF.
//

import PDFKit
import WebKit
import XCTest

@testable import MarkDevKit

@MainActor
final class WebKitDocumentPrinterTests: XCTestCase {
    private var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("markdev-pdf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Runs an export and waits for it within `limit`, so a print that never
    /// ends fails this test instead of hanging the whole suite.
    ///
    /// The wait alone is not enough. When the print system fails it can put
    /// up AppKit's own app-modal alert, and that alert runs a modal loop
    /// nested under XCTest's waiter: the export ends inside it, but the test
    /// cannot return until somebody dismisses the alert, and in a test run
    /// nobody does. So a modal window still up afterwards is a failure, and
    /// is stopped here so the suite can go on.
    private func export(
        _ printer: WebKitDocumentPrinter,
        html: String,
        to destination: URL,
        within limit: TimeInterval = 120,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Result<Void, Error>? {
        let ended = expectation(description: "the export ended")
        let outcome = ExportOutcome()
        Task { @MainActor in
            do {
                try await printer.exportPDF(
                    html: html, baseURL: nil, paperSize: .letter, margins: .default, to: destination)
                outcome.result = .success(())
            } catch {
                outcome.result = .failure(error)
            }
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: limit)
        if let modal = NSApplication.shared.modalWindow {
            XCTFail(
                "the export left an app-modal \(type(of: modal)) up for somebody to dismiss",
                file: file, line: line)
            NSApplication.shared.stopModal()
            if let wake = NSEvent.otherEvent(
                with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)
            {
                NSApplication.shared.postEvent(wake, atStart: false)
            }
        }
        return outcome.result
    }

    private func renderedHTML(_ markdown: String) throws -> String {
        try HTMLExporter.render(
            markdown: markdown, title: "Printer Test",
            configuration: HTMLExportConfiguration(
                fileURLs: true, theme: .light, paperSize: .letter, margins: .default))
    }

    /// A reported export is a PDF on disk whose pages carry the note's text.
    /// Measuring only that a file appeared would pass over a blank page,
    /// which is what an off-screen print with an empty printing view makes.
    func testExportedPDFExistsAndCarriesTheNotesText() async throws {
        let html = try renderedHTML(
            "# Quarterly Zebra Census\n\nThe striped population held steady at forty-two.\n")
        let destination = scratch.appendingPathComponent("census.pdf")

        let outcome = await export(WebKitDocumentPrinter(), html: html, to: destination)
        try XCTUnwrap(outcome, "the export did not end").get()

        let document = try XCTUnwrap(PDFDocument(url: destination), "no readable PDF was written")
        XCTAssertGreaterThan(document.pageCount, 0)
        let text = try XCTUnwrap(document.string)
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "blank PDF")
        XCTAssertTrue(text.contains("Zebra Census"), text)
        XCTAssertTrue(text.contains("forty-two"), text)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        XCTAssertEqual(leftovers, ["census.pdf"], "the staging file must not survive")
    }

    /// Multi-line MathML environments (aligned equations with numbering,
    /// piecewise cases, bordered arrays, and negated operators) render cleanly
    /// through WebKit into a non-empty PDF carrying the equation text and
    /// generated equation numbers.
    func testExportedPDFRendersMultiLineMathMLWithEquationNumbering() async throws {
        let markdown = """
            # MathML Print Conformance

            $$
            \\begin{align}
            a + b &= c \\\\[0.5em]
            g + h &= k
            \\end{align}
            $$

            $$
            f(x) = \\begin{cases}
            x^2 & x \\ge 0 \\\\
            -x & x < 0
            \\end{cases}
            $$

            $$
            \\begin{array}{|l:r|}
            \\hline
            p & q \\\\
            \\hdashline
            r & s \\\\
            \\hline
            \\end{array}
            $$

            $$
            u \\not{=} v
            $$
            """
        let html = try renderedHTML(markdown)
        XCTAssertTrue(html.contains("<math"), "expected MathML markup in rendered HTML")
        XCTAssertTrue(html.contains("menv-with-eqn"), "expected numbered align table class")
        XCTAssertTrue(html.contains("mop-negated"), "expected negated operator class")

        let destination = scratch.appendingPathComponent("mathml.pdf")
        let outcome = await export(WebKitDocumentPrinter(), html: html, to: destination)
        try XCTUnwrap(outcome, "the export did not end").get()

        let document = try XCTUnwrap(PDFDocument(url: destination), "no readable PDF was written")
        XCTAssertGreaterThan(document.pageCount, 0)
        let text = try XCTUnwrap(document.string)
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "blank PDF")
        XCTAssertTrue(text.contains("MathML Print Conformance"), text)
        XCTAssertTrue(text.contains("a") && text.contains("c"), "expected rendered equation text: \(text)")
        XCTAssertTrue(text.contains("(1)"), "expected first equation number in PDF text: \(text)")
        XCTAssertTrue(text.contains("(2)"), "expected second equation number in PDF text: \(text)")
        XCTAssertFalse(
            text.contains("(3)"), "expected spacer row not to increment equation number: \(text)")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        XCTAssertEqual(leftovers, ["mathml.pdf"], "the staging file must not survive")
    }

    /// A print that wrote nothing is a failure, not an export. Before this was
    /// checked, a destination the print system could not write to came back
    /// as success and the studio announced a PDF that did not exist.
    func testAPrintThatWritesNothingThrowsInsteadOfReportingSuccess() async throws {
        let html = try renderedHTML("# Nowhere\n\nThis cannot be written.\n")
        let destination = scratch
            .appendingPathComponent("missing-folder", isDirectory: true)
            .appendingPathComponent("nowhere.pdf")

        let outcome = await export(WebKitDocumentPrinter(), html: html, to: destination)
        do {
            try XCTUnwrap(outcome, "the export did not end").get()
            XCTFail("an export that wrote no PDF reported success")
        } catch let error as HTMLExporterError {
            XCTAssertEqual(error, .renderingFailed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    /// A folder that exists but refuses writes fails inside the print system
    /// itself, past every check the printer makes up front. The export must
    /// end, promptly and as a failure, rather than as a success or a hang.
    func testAPrintIntoAFolderThatRefusesWritesEndsAsAFailure() async throws {
        let html = try renderedHTML("# Locked\n\nThis folder refuses writes.\n")
        let locked = scratch.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }
        let printer = WebKitDocumentPrinter()
        printer.completionTimeout = .seconds(20)
        let started = ContinuousClock.now

        let outcome = await export(
            printer, html: html, to: locked.appendingPathComponent("locked.pdf"), within: 60)
        do {
            try XCTUnwrap(outcome, "the export did not end").get()
            XCTFail("a print into a read-only folder reported success")
        } catch let error as HTMLExporterError {
            XCTAssertEqual(error, .renderingFailed)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(60))
    }

    /// A print that never calls back -- the shape of a failure AppKit catches
    /// and swallows -- ends at its deadline as a failure with its own error,
    /// and takes the off-screen window down rather than leaving it behind.
    func testAPrintThatNeverCallsBackEndsAtItsDeadline() async throws {
        let html = try renderedHTML("# Silent\n\nThe print system never answers.\n")
        let destination = scratch.appendingPathComponent("silent.pdf")
        let printer = WebKitDocumentPrinter()
        printer.completionTimeout = .milliseconds(300)
        printer.runOperation = { _, _, _ in nil }
        let started = ContinuousClock.now

        let outcome = await export(printer, html: html, to: destination, within: 30)
        do {
            try XCTUnwrap(outcome, "the export did not end").get()
            XCTFail("a print that never called back reported success")
        } catch let error as HTMLExporterError {
            XCTAssertEqual(error, .printingTimedOut)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(30))
        XCTAssertNil(printer.offscreenHost, "the off-screen window outlived a timed-out print")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
    }

    /// The completion and the deadline race, and a print system that reports
    /// more than once must not resume the export twice -- that is a crash.
    func testACompletionReportedTwiceEndsTheExportOnce() async throws {
        let html = try renderedHTML("# Twice\n\nReported twice.\n")
        let destination = scratch.appendingPathComponent("twice.pdf")
        let printer = WebKitDocumentPrinter()
        printer.completionTimeout = .milliseconds(200)
        printer.runOperation = { _, _, completion in
            completion(false)
            completion(true)
            return nil
        }

        let outcome = await export(printer, html: html, to: destination, within: 30)
        do {
            try XCTUnwrap(outcome, "the export did not end").get()
            XCTFail("a print that reported failure first was taken as a success")
        } catch let error as HTMLExporterError {
            XCTAssertEqual(error, .renderingFailed)
        }
        // Past the deadline too: the watchdog must find nothing left to resume.
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(printer.offscreenHost)
    }

    /// A completion that arrives after the deadline has already ended the
    /// export is ignored, not delivered to a continuation that is gone.
    func testACompletionAfterTheDeadlineIsIgnored() async throws {
        let html = try renderedHTML("# Late\n\nReported too late.\n")
        let destination = scratch.appendingPathComponent("late.pdf")
        let printer = WebKitDocumentPrinter()
        printer.completionTimeout = .milliseconds(200)
        let late = LateCompletion()
        printer.runOperation = { _, _, completion in
            late.completion = completion
            return nil
        }

        let outcome = await export(printer, html: html, to: destination, within: 30)
        do {
            try XCTUnwrap(outcome, "the export did not end").get()
            XCTFail("a print that never called back in time reported success")
        } catch let error as HTMLExporterError {
            XCTAssertEqual(error, .printingTimedOut)
        }
        let completion = try XCTUnwrap(late.completion, "the runner was never started")
        completion(true)
        completion(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    /// The load is bounded as well as the print: a page that never reports
    /// back ends the export at the load deadline, with the window taken down.
    func testALoadThatDoesNotFinishInTimeEndsTheExport() async throws {
        let html = try renderedHTML("# Slow\n\nNever loads in time.\n")
        let destination = scratch.appendingPathComponent("slow.pdf")
        let printer = WebKitDocumentPrinter()
        printer.loadTimeout = .zero
        printer.runOperation = { _, _, _ in
            XCTFail("a print was started for a page that never loaded")
            return nil
        }

        let outcome = await export(printer, html: html, to: destination, within: 30)
        do {
            try XCTUnwrap(outcome, "the export did not end").get()
            XCTFail("an export whose page never loaded reported success")
        } catch let error as HTMLExporterError {
            XCTAssertEqual(error, .printingTimedOut)
        }
        XCTAssertNil(printer.offscreenHost, "the off-screen window outlived a load that timed out")
    }

    /// Export pages are documents: no web view the studio builds runs script,
    /// whatever the page's own policy would allow.
    func testExportWebViewsDoNotRunContentJavaScript() {
        let configuration = ExportWebViewConfiguration.make()
        XCTAssertFalse(configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(configuration.websiteDataStore.isPersistent)
    }
}

/// A print completion a test keeps to deliver after the export has ended.
@MainActor
private final class LateCompletion {
    var completion: (@MainActor (Bool) -> Void)?
}

/// What an export run on its own task came back with.
@MainActor
private final class ExportOutcome {
    var result: Result<Void, Error>?
}
