//
//  WebKitDocumentPrinter.swift
//  MarkDevKit
//
//  Light-mode paginated printing and PDF export through an off-screen
//  WKWebView. It lives in the framework rather than the app so the PDF it
//  writes can be tested.
//

import AppKit
import WebKit

// MARK: - Light-Mode WebKit Printer & PDF Exporter

@MainActor
public final class WebKitDocumentPrinter: NSObject, WKNavigationDelegate {
    public static let shared = WebKitDocumentPrinter()

    private var activeWebView: WKWebView?
    private var loadContinuation: CheckedContinuation<Void, Error>?

    private func makePrintInfo(
        paperSize: ExportPaperSize,
        margins: ExportMarginPreset,
        saveURL: URL? = nil
    ) -> NSPrintInfo {
        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo()
        info.paperSize = paperSize.sizeInPoints
        let m = margins.marginInPoints
        info.topMargin = m
        info.bottomMargin = m
        info.leftMargin = m
        info.rightMargin = m
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        if let saveURL {
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = saveURL
        } else {
            info.jobDisposition = .spool
        }
        return info
    }

    private func loadLightModeWebView(
        html: String,
        baseURL: URL?,
        paperSize: ExportPaperSize
    ) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let size = paperSize.sizeInPoints
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            configuration: config)
        // Always force light appearance so macOS Dark Mode never leaks into print/PDF output.
        webView.appearance = NSAppearance(named: .aqua)
        webView.navigationDelegate = self
        activeWebView = webView

        if let pending = loadContinuation {
            loadContinuation = nil
            pending.resume(throwing: CancellationError())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            loadContinuation = continuation
            webView.loadHTMLString(html, baseURL: baseURL)
        }
        return webView
    }

    public func print(
        html: String,
        baseURL: URL?,
        paperSize: ExportPaperSize = .letter,
        margins: ExportMarginPreset = .default,
        window: NSWindow?
    ) async throws {
        let webView = try await loadLightModeWebView(
            html: html, baseURL: baseURL, paperSize: paperSize)
        let info = makePrintInfo(paperSize: paperSize, margins: margins)
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        if let window {
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            operation.run()
        }
    }

    public func exportPDF(
        html: String,
        baseURL: URL?,
        paperSize: ExportPaperSize = .letter,
        margins: ExportMarginPreset = .default,
        to destination: URL
    ) async throws {
        guard BoundedRegularFileReader.hasLocalFileAuthority(destination) else {
            throw HTMLExporterError.unsupportedLocation(destination)
        }
        let webView = try await loadLightModeWebView(
            html: html, baseURL: baseURL, paperSize: paperSize)
        let info = makePrintInfo(paperSize: paperSize, margins: margins, saveURL: destination)
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.run()
    }

    public static func makeShareItems(
        markdown: String,
        title: String,
        configuration: HTMLExportConfiguration
    ) -> [Any] {
        var items: [Any] = []
        if let html = try? HTMLExporter.render(
            markdown: markdown, title: title, configuration: configuration),
            let data = html.data(using: .utf8),
            let attributed = try? NSAttributedString(
                data: data,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue,
                ],
                documentAttributes: nil)
        {
            items.append(attributed)
        }
        if let previewURL = try? HTMLExporter.writeBrowserPreview(
            markdown: markdown,
            title: title,
            baseDirectory: configuration.baseDirectory,
            vaultRoot: configuration.vaultRoot)
        {
            items.append(previewURL)
        }
        if items.isEmpty {
            items.append(markdown)
        }
        return items
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    public func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        loadContinuation?.resume(throwing: error)
        loadContinuation = nil
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        loadContinuation?.resume(throwing: error)
        loadContinuation = nil
    }
}
