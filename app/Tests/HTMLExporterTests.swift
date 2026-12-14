import XCTest

@testable import MarkDevKit

final class HTMLExporterTests: XCTestCase {
    func testRendersMarkdownAndMakesRawHTMLInert() throws {
        let html = try HTMLExporter.render(
            markdown: "# Heading\n\nA **strong** idea.\n\n<script>owned()</script>",
            title: "<img src=x onerror=owned()>")

        XCTAssertTrue(html.contains("<h1 id=\"heading\">Heading"))
        XCTAssertTrue(html.contains("<strong>strong</strong>"))
        XCTAssertFalse(html.contains("<script>"))
        XCTAssertFalse(html.contains("<img src=x"))
        XCTAssertTrue(html.contains("&lt;script&gt;"))
        XCTAssertTrue(html.contains("default-src 'none'"))
    }

    func testWritingToAnUnavailableDestinationThrows() throws {
        let missingParent = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevMissing-\(UUID().uuidString)", isDirectory: true)
        let destination = missingParent.appendingPathComponent("note.html")

        XCTAssertThrowsError(
            try HTMLExporter.write(markdown: "body", title: "Note", to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testRemoteAuthorityFileURLCannotAliasALocalExportDestination() throws {
        let localDestination = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevHostAuthority-\(UUID().uuidString).html")
        defer { try? FileManager.default.removeItem(at: localDestination) }

        var components = URLComponents()
        components.scheme = "file"
        components.host = "remote.example"
        components.percentEncodedPath = localDestination.path
        let remoteAuthority = try XCTUnwrap(components.url)
        XCTAssertTrue(
            remoteAuthority.isFileURL,
            "the regression requires Foundation's permissive file-URL classification")

        XCTAssertThrowsError(
            try HTMLExporter.write(markdown: "body", title: "Note", to: remoteAuthority)
        ) { error in
            XCTAssertEqual(
                error as? HTMLExporterError,
                .unsupportedLocation(remoteAuthority))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: localDestination.path),
            "a remote-authority URL must not be collapsed into its local path")
    }

    func testUnicodeAndNulRoundTripWithoutTruncation() throws {
        let html = try HTMLExporter.render(markdown: "before\0after 🧪", title: "β\0title")

        XCTAssertTrue(html.contains("before�after 🧪"))
        XCTAssertTrue(html.contains("β�title"))
        XCTAssertFalse(html.utf8.contains(0))
    }

    func testOversizedTitleIsRefusedBeforeCrossingTheFFIBoundary() {
        let title = String(repeating: "t", count: HTMLExporter.maximumTitleBytes + 1)

        XCTAssertThrowsError(try HTMLExporter.render(markdown: "body", title: title)) { error in
            XCTAssertEqual(
                error as? HTMLExporterError,
                .titleTooLarge(maximumBytes: HTMLExporter.maximumTitleBytes))
        }
    }

    func testBaseDirectoryEmbedsLocalSVGForBrowsers() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevEmbed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="2" height="2"/>"#.utf8)
            .write(to: folder.appendingPathComponent("mark.svg"))

        let embedded = try HTMLExporter.render(
            markdown: "![Mark](mark.svg)", title: "Note", baseDirectory: folder)
        let plain = try HTMLExporter.render(markdown: "![Mark](mark.svg)", title: "Note")

        XCTAssertTrue(embedded.contains("src=\"data:image/svg+xml;base64,"))
        XCTAssertTrue(plain.contains("src=\"mark.svg\""))
    }

    func testBrowserPreviewIsWrittenToAPrivateUniqueFile() throws {
        let first = try HTMLExporter.writeBrowserPreview(
            markdown: "# Preview", title: "Same", baseDirectory: nil)
        let second = try HTMLExporter.writeBrowserPreview(
            markdown: "# Preview", title: "Same", baseDirectory: nil)
        defer {
            try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: second.deletingLastPathComponent())
        }

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, "Same.html")
        XCTAssertTrue(
            first.path.hasPrefix(HTMLExporter.browserPreviewDirectory.standardizedFileURL.path)
                || first.path.hasPrefix(HTMLExporter.browserPreviewDirectory.path))
        let html = try String(contentsOf: first, encoding: .utf8)
        XCTAssertTrue(html.contains("<h1 id=\"preview\">Preview"))
    }

    func testPreviewFileNamesAreSinglePathComponents() {
        XCTAssertEqual(HTMLExporter.previewFileName(for: "Plan"), "Plan.html")
        XCTAssertEqual(HTMLExporter.previewFileName(for: "a/b:c"), "a-b-c.html")
        XCTAssertEqual(HTMLExporter.previewFileName(for: "   "), "Document.html")
        XCTAssertEqual(HTMLExporter.previewFileName(for: ".hidden"), "Document.hidden.html")
        XCTAssertFalse(HTMLExporter.previewFileName(for: "../../etc").contains("/"))
    }

    func testExportLinksPointFromTheSavedPageAndPreviewsUseFileURLs() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevLinks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = root.appendingPathComponent("Notes", isDirectory: true)
        let exports = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        try Data("# Other".utf8).write(to: notes.appendingPathComponent("Other.md"))

        let destination = exports.appendingPathComponent("Page.html")
        try HTMLExporter.write(
            markdown: "[[Other]]", title: "Page", baseDirectory: notes, to: destination)
        let saved = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertTrue(saved.contains("href=\"../Notes/Other.md\""))

        let preview = try HTMLExporter.writeBrowserPreview(
            markdown: "[[Other]]", title: "Page", baseDirectory: notes)
        defer { try? FileManager.default.removeItem(at: preview.deletingLastPathComponent()) }
        let previewed = try String(contentsOf: preview, encoding: .utf8)
        XCTAssertTrue(previewed.contains("href=\"file://"))
        XCTAssertTrue(previewed.contains("/Notes/Other.md\""))
    }

    func testVaultSiteExportWritesLinkedPagesAndAnIndex() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevSite-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let projects = vault.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try Data("Go to [[Plan]].".utf8).write(to: vault.appendingPathComponent("Home.md"))
        try Data("# Plan".utf8).write(to: projects.appendingPathComponent("Plan.md"))
        let site = root.appendingPathComponent("Site", isDirectory: true)

        let report = try HTMLExporter.exportVaultSite(vaultRoot: vault, to: site)
        XCTAssertEqual(report.pages, 2)
        XCTAssertTrue(report.skipped.isEmpty)
        let home = try String(
            contentsOf: site.appendingPathComponent("Home.html"), encoding: .utf8)
        XCTAssertTrue(home.contains("href=\"Projects/Plan.html\""))
        XCTAssertTrue(FileManager.default.fileExists(atPath: report.indexURL.path))

        XCTAssertThrowsError(try HTMLExporter.exportVaultSite(vaultRoot: vault, to: vault)) {
            error in
            guard case .siteExportFailed = error as? HTMLExporterError else {
                return XCTFail("expected a site failure, got \(error)")
            }
        }
    }

    func testConfiguredHTMLRenderSupportsRemoteMediaThemeAndPrintPresets() throws {
        let config = HTMLExportConfiguration(
            remoteMedia: true,
            theme: .light,
            paperSize: .a4,
            margins: .narrow)
        let html = try HTMLExporter.render(
            markdown: "# Spec\n\n![Badge](https://img.shields.io/badge/build-passing-0969da)",
            title: "Spec",
            configuration: config)

        XCTAssertTrue(html.contains("img-src 'self' data: file: https: http:;"))
        XCTAssertTrue(html.contains("referrerpolicy=\"no-referrer\""))
        XCTAssertTrue(html.contains("@page { size: A4; margin: 0.4in; }"))
        XCTAssertFalse(html.contains("script-src"))
    }

    /// The configuration Export Studio passes is the one options surface, so
    /// it carries the dialect as well — the default being the Obsidian one.
    func testConfiguredRenderAndSiteExportCarryTheDialectPolicy() throws {
        let source = "Keep ==hi== and %%hidden%%."
        let obsidian = try HTMLExporter.render(
            markdown: source, title: "D", configuration: HTMLExportConfiguration())
        XCTAssertTrue(obsidian.contains("<mark>hi</mark>"))
        let strict = try HTMLExporter.render(
            markdown: source, title: "D",
            configuration: HTMLExportConfiguration(dialectPolicy: .strictGFM))
        XCTAssertFalse(strict.contains("<mark>"))
        XCTAssertTrue(strict.contains("%%hidden%%"))

        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevConfiguredDialect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try Data(source.utf8).write(to: vault.appendingPathComponent("index.md"))
        let report = try HTMLExporter.exportVaultSite(
            vaultRoot: vault, to: root.appendingPathComponent("Site", isDirectory: true),
            configuration: SiteExportConfiguration(dialectPolicy: .strictGFM))
        let page = try String(contentsOf: report.indexURL, encoding: .utf8)
        XCTAssertFalse(page.contains("<mark>"))
        XCTAssertTrue(page.contains("%%hidden%%"))

        let roundTripped = try JSONDecoder().decode(
            SiteExportConfiguration.self,
            from: JSONEncoder().encode(SiteExportConfiguration(dialectPolicy: .autoDetectVault)))
        XCTAssertEqual(roundTripped.dialectPolicy, .autoDetectVault)
    }

    func testConfiguredVaultSiteExportPreservesIndexAndEmitsSearchAndDiscoveryFiles() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevConfiguredSite-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let guides = vault.appendingPathComponent("Guides", isDirectory: true)
        try FileManager.default.createDirectory(at: guides, withIntermediateDirectories: true)
        try Data("# Custom Home\n\nSee [[Start]].".utf8)
            .write(to: vault.appendingPathComponent("index.md"))
        try Data("# Start\n\nBack to [[index]].".utf8)
            .write(to: guides.appendingPathComponent("Start.md"))
        let site = root.appendingPathComponent("Site", isDirectory: true)

        let config = SiteExportConfiguration(
            remoteMedia: true,
            baseURL: "https://docs.example.com",
            search: true)
        let report = try HTMLExporter.exportVaultSite(
            vaultRoot: vault, to: site, configuration: config)

        XCTAssertEqual(report.pages, 2)
        let indexHTML = try String(contentsOf: report.indexURL, encoding: .utf8)
        XCTAssertTrue(indexHTML.contains("Custom Home"))
        XCTAssertTrue(indexHTML.contains("script-src 'self'"))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: site.appendingPathComponent("search-index.json").path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: site.appendingPathComponent("sitemap.xml").path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: site.appendingPathComponent("robots.txt").path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: site.appendingPathComponent("llms.txt").path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: site.appendingPathComponent("rss.xml").path))

        let preview = try HTMLExporter.renderSitePreview(
            vaultRoot: vault, configuration: config)
        XCTAssertTrue(preview.contains("Custom Home"))
        XCTAssertTrue(preview.contains("site-nav"))
    }
}
