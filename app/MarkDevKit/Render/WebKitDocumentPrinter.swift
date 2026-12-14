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

/// The one configuration every export web view is built from: the live
/// preview in the Export Studio and the off-screen printer alike.
///
/// Exported pages are documents, not applications. Standalone HTML is already
/// script-free by its CSP, but a vault-site preview or a note's raw HTML
/// reaching WebKit must not get to run script either, and the content-level
/// switch holds whatever the page's own policy says.
public enum ExportWebViewConfiguration {
    @MainActor
    public static func make() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        return configuration
    }
}

@MainActor
public final class WebKitDocumentPrinter: NSObject, WKNavigationDelegate {
    public static let shared = WebKitDocumentPrinter()

    private var activeWebView: WKWebView?
    /// A borderless window that is never shown. WebKit paginates a printing
    /// view only once its web view is hosted in a window: unhosted, the same
    /// print reported no page range and ran on writing pages without end.
    private var offscreenHost: NSWindow?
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
        let config = ExportWebViewConfiguration.make()
        let size = paperSize.sizeInPoints
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            configuration: config)
        // Always force light appearance so macOS Dark Mode never leaks into print/PDF output.
        webView.appearance = NSAppearance(named: .aqua)
        webView.navigationDelegate = self
        let host = NSWindow(
            contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = webView
        offscreenHost?.contentView = nil
        offscreenHost = host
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
        // A folder that is not there fails inside the print system, which
        // reports it by catching its own exception and never calling back.
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: destination.deletingLastPathComponent().path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            throw HTMLExporterError.renderingFailed
        }
        let webView = try await loadLightModeWebView(
            html: html, baseURL: baseURL, paperSize: paperSize)
        // The PDF is printed beside the destination and moved over it only
        // once it exists and is non-empty, so a failed print can neither be
        // reported as an export nor leave a partial file where the reader
        // asked for one -- nor be mistaken for success because an older file
        // already sat at that path.
        let fileManager = FileManager.default
        let staging = destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
        defer { try? fileManager.removeItem(at: staging) }
        let info = makePrintInfo(paperSize: paperSize, margins: margins, saveURL: staging)
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        // WebKit paginates whatever frame its printing view has, and asks for
        // it before laying anything out; an empty one is refused outright.
        if let printingView = operation.view, printingView.frame.isEmpty {
            printingView.frame = webView.bounds
        }
        // Run as a window-modal operation, never `run()`: the synchronous
        // form blocks the main actor while WebKit's printing view waits on its
        // web content process, and was measured writing an unbounded PDF --
        // 3.5 GB before it was stopped -- for a two-line note.
        guard let host = offscreenHost, await runModal(operation, for: host) else {
            throw HTMLExporterError.renderingFailed
        }
        let size = (try? fileManager.attributesOfItem(atPath: staging.path)[.size] as? Int) ?? 0
        guard size > 0 else { throw HTMLExporterError.renderingFailed }
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: destination)
        }
    }

    /// How long a PDF export waits for the print system to report back. A
    /// failure inside it -- a destination it cannot write, say -- is caught
    /// by AppKit and never reaches the completion, so without a bound the
    /// export would wait forever.
    var completionTimeout: Duration = .seconds(180)

    private func runModal(_ operation: NSPrintOperation, for window: NSWindow) async -> Bool {
        let timeout = completionTimeout
        let success = await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            let completion = PrintOperationCompletion(continuation)
            // AppKit does not retain the delegate of a window-modal run.
            pendingCompletion = completion
            operation.runModal(
                for: window, delegate: completion,
                didRun: #selector(PrintOperationCompletion.printOperationDidRun(_:success:contextInfo:)),
                contextInfo: nil)
            Task { @MainActor [weak completion] in
                try? await Task.sleep(for: timeout)
                completion?.finish(false)
            }
        }
        pendingCompletion = nil
        return success
    }

    private var pendingCompletion: PrintOperationCompletion?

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

/// Bridges `NSPrintOperation`'s window-modal completion selector to async.
@MainActor
private final class PrintOperationCompletion: NSObject {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    @objc func printOperationDidRun(
        _ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?
    ) {
        finish(success)
    }

    /// Resumes once; whichever of the completion and the timeout comes first.
    func finish(_ success: Bool) {
        continuation?.resume(returning: success)
        continuation = nil
    }
}
