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
    private(set) var offscreenHost: NSWindow?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var loadWatchdog: Task<Void, Never>?

    /// How long the page may take to load into the off-screen web view. A
    /// load that never reports back -- its web content process gone, say --
    /// ends here as a failure rather than holding the export open.
    var loadTimeout: Duration = .seconds(60)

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

        finishLoad(throwing: CancellationError())
        let timeout = loadTimeout
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                loadContinuation = continuation
                // Armed before the load starts, so nothing the load does can
                // keep the deadline from being set.
                loadWatchdog = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.finishLoad(throwing: HTMLExporterError.printingTimedOut)
                }
                webView.loadHTMLString(html, baseURL: baseURL)
            }
        } catch {
            tearDown(host)
            throw error
        }
        return webView
    }

    /// Ends the pending load, if there is one, exactly once.
    private func finishLoad(throwing error: Error? = nil) {
        loadWatchdog?.cancel()
        loadWatchdog = nil
        guard let pending = loadContinuation else { return }
        loadContinuation = nil
        if let error {
            pending.resume(throwing: error)
        } else {
            pending.resume()
        }
    }

    /// Takes the off-screen web view and its window down -- but only if they
    /// are still the ones this export built, so a later export's are left alone.
    private func tearDown(_ host: NSWindow) {
        guard offscreenHost === host else { return }
        activeWebView?.stopLoading()
        activeWebView?.navigationDelegate = nil
        activeWebView = nil
        host.contentView = nil
        host.orderOut(nil)
        offscreenHost = nil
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
        // Nor may the print system be the one to find out that a folder
        // refuses writes. It reports that by catching its own exception and
        // putting up an app-modal alert, whose nested modal loop holds the
        // caller until somebody clicks it away -- in a test run, forever.
        let fileManager = FileManager.default
        guard fileManager.isWritableFile(atPath: destination.deletingLastPathComponent().path) else {
            throw HTMLExporterError.renderingFailed
        }
        // The PDF is printed into a private staging folder and moved over the
        // destination only once it exists and is non-empty, so a failed print
        // can neither be reported as an export nor leave a partial file where
        // the reader asked for one -- nor be mistaken for success because an
        // older file already sat at that path. The print system therefore only
        // ever writes into a folder this export created, and a folder that
        // stops accepting writes after the check above fails in the move,
        // as a thrown error, not inside the print system.
        let stagingFolder = try fileManager.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: destination, create: true)
        defer { try? fileManager.removeItem(at: stagingFolder) }
        let staging = stagingFolder.appendingPathComponent(
            destination.lastPathComponent, isDirectory: false)
        let webView = try await loadLightModeWebView(
            html: html, baseURL: baseURL, paperSize: paperSize)
        guard let host = offscreenHost else { throw HTMLExporterError.renderingFailed }
        defer { tearDown(host) }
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
        switch await runModal(operation, for: host) {
        case .completed: break
        case .failed: throw HTMLExporterError.renderingFailed
        case .timedOut: throw HTMLExporterError.printingTimedOut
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
    /// print that never calls its completion ends here, as a failure, rather
    /// than holding the export open forever.
    var completionTimeout: Duration = .seconds(180)

    /// Starts a configured print operation against its host window and calls
    /// `completion` when it has run. What it returns is kept alive until the
    /// export ends: AppKit does not retain the delegate of a window-modal run.
    typealias PrintOperationRunner = @MainActor (
        _ operation: NSPrintOperation,
        _ window: NSWindow,
        _ completion: @escaping @MainActor (_ success: Bool) -> Void
    ) -> AnyObject?

    /// The seam tests use to stand in for the print system: one that never
    /// calls back, calls back twice, or calls back after the deadline.
    var runOperation: PrintOperationRunner = WebKitDocumentPrinter.runWindowModal

    static func runWindowModal(
        _ operation: NSPrintOperation,
        for window: NSWindow,
        completion: @escaping @MainActor (Bool) -> Void
    ) -> AnyObject? {
        let delegate = PrintOperationDidRun(completion)
        operation.runModal(
            for: window, delegate: delegate,
            didRun: #selector(PrintOperationDidRun.printOperationDidRun(_:success:contextInfo:)),
            contextInfo: nil)
        return delegate
    }

    private func runModal(_ operation: NSPrintOperation, for window: NSWindow) async -> PrintOutcome {
        let timeout = completionTimeout
        let runner = runOperation
        let completion = PrintOperationCompletion()
        let outcome = await withCheckedContinuation {
            (continuation: CheckedContinuation<PrintOutcome, Never>) in
            completion.continuation = continuation
            // Armed before the operation starts, so an operation that never
            // returns control -- or never calls back -- still has a deadline.
            completion.watchdog = Task { @MainActor [weak completion] in
                do { try await Task.sleep(for: timeout) } catch { return }
                completion?.finish(.timedOut)
            }
            completion.retained = runner(operation, window) { [weak completion] success in
                completion?.finish(success ? .completed : .failed)
            }
        }
        withExtendedLifetime(completion) {}
        return outcome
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
        guard webView === activeWebView else { return }
        finishLoad()
    }

    public func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        guard webView === activeWebView else { return }
        finishLoad(throwing: error)
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        guard webView === activeWebView else { return }
        finishLoad(throwing: error)
    }

    /// A web content process that dies mid-load reports neither a finish nor
    /// a failure, so without this the load would wait out its whole deadline.
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === activeWebView else { return }
        finishLoad(throwing: HTMLExporterError.renderingFailed)
    }
}

/// How a print operation ended.
enum PrintOutcome: Equatable {
    case completed
    case failed
    case timedOut
}

/// The one place a print's outcome is decided: the operation's completion
/// and the deadline race, and whichever comes first resumes the export.
@MainActor
private final class PrintOperationCompletion {
    var continuation: CheckedContinuation<PrintOutcome, Never>?
    var watchdog: Task<Void, Never>?
    /// Whatever the runner needs kept alive while the operation runs.
    var retained: AnyObject?

    /// Resumes once; every later call -- a second completion, or a deadline
    /// that fires after the completion -- is ignored.
    func finish(_ outcome: PrintOutcome) {
        guard let continuation else { return }
        self.continuation = nil
        watchdog?.cancel()
        watchdog = nil
        continuation.resume(returning: outcome)
    }
}

/// Bridges `NSPrintOperation`'s window-modal completion selector to a closure.
@MainActor
private final class PrintOperationDidRun: NSObject {
    private let completion: @MainActor (Bool) -> Void

    init(_ completion: @escaping @MainActor (Bool) -> Void) {
        self.completion = completion
    }

    @objc func printOperationDidRun(
        _ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?
    ) {
        completion(success)
    }
}
