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

        try await WebKitDocumentPrinter().exportPDF(
            html: html, baseURL: nil, paperSize: .letter, margins: .default, to: destination)

        let document = try XCTUnwrap(PDFDocument(url: destination), "no readable PDF was written")
        XCTAssertGreaterThan(document.pageCount, 0)
        let text = try XCTUnwrap(document.string)
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "blank PDF")
        XCTAssertTrue(text.contains("Zebra Census"), text)
        XCTAssertTrue(text.contains("forty-two"), text)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        XCTAssertEqual(leftovers, ["census.pdf"], "the staging file must not survive")
    }

    /// A print that wrote nothing is a failure, not an export. Before this was
    /// checked, a destination the print system could not write to came back
    /// as success and the studio announced a PDF that did not exist.
    func testAPrintThatWritesNothingThrowsInsteadOfReportingSuccess() async throws {
        let html = try renderedHTML("# Nowhere\n\nThis cannot be written.\n")
        let destination = scratch
            .appendingPathComponent("missing-folder", isDirectory: true)
            .appendingPathComponent("nowhere.pdf")

        do {
            try await WebKitDocumentPrinter().exportPDF(
                html: html, baseURL: nil, paperSize: .letter, margins: .default, to: destination)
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

        do {
            try await printer.exportPDF(
                html: html, baseURL: nil, paperSize: .letter, margins: .default,
                to: locked.appendingPathComponent("locked.pdf"))
            XCTFail("a print into a read-only folder reported success")
        } catch let error as HTMLExporterError {
            XCTAssertEqual(error, .renderingFailed)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(60))
    }

    /// Export pages are documents: no web view the studio builds runs script,
    /// whatever the page's own policy would allow.
    func testExportWebViewsDoNotRunContentJavaScript() {
        let configuration = ExportWebViewConfiguration.make()
        XCTAssertFalse(configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(configuration.websiteDataStore.isPersistent)
    }
}
