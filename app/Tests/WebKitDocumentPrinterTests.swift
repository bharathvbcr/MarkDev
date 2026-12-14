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

    /// Export pages are documents: no web view the studio builds runs script,
    /// whatever the page's own policy would allow.
    func testExportWebViewsDoNotRunContentJavaScript() {
        let configuration = ExportWebViewConfiguration.make()
        XCTAssertFalse(configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(configuration.websiteDataStore.isPersistent)
    }
}
