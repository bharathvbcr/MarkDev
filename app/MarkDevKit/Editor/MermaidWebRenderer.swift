//
//  MermaidWebRenderer.swift
//  MarkDevKit
//
//  Sandboxed offline mermaid.js WebKit renderer for the macOS app.
//  Compiled out of MarkDevQuickLook, which retains the native BeautifulMermaid path.
//

#if !MARKDEV_QUICKLOOK

import AppKit
import BeautifulMermaid
import Foundation
import WebKit

/// Abstraction over the off-main-actor Mermaid WebKit renderer so tests can
/// inject deterministic fakes for deduplication, cancellation, and prefetching.
@MainActor
protocol MermaidWebRendering: AnyObject {
    func renderDiagram(
        _ source: String,
        maxWidth: CGFloat,
        dark: Bool,
        scale: CGFloat
    ) async -> Result<RenderedContent, RenderFailure>
}

/// Renders Mermaid diagrams using a bundled, offline `mermaid.min.js` inside a
/// sandboxed off-screen `WKWebView`.
///
/// Security and stability boundaries:
/// - **Offline only**: `mermaid.min.js` is loaded from the `MarkDevKit` bundle
///   via `WKUserScript`. The HTML host carries a strict CSP (`default-src 'none';
///   script-src 'none'; ...`) blocking inline scripts, `eval`, and all network
///   requests.
/// - **Navigation denial**: `WKNavigationDelegate` permits only the initial
///   `about:blank` main-frame load and cancels all other requests (network,
///   `file:`, `data:`, link clicks, and subframes).
/// - **Strict Mermaid mode**: `securityLevel: 'strict'` neutralizes `<script>`,
///   event handlers, and interactive click callbacks while allowing formatted
///   HTML labels (`<b>`, `<code>`, `<br/>`).
/// - **Bounded execution**: enforces the 64 KB input cap, a per-diagram timeout
///   that recycles the `WKWebView` process on hang or crash, and an inactivity
///   window that tears down idle `WKWebView` instances to reclaim memory.
@MainActor
public final class MermaidWebRenderer: NSObject, MermaidWebRendering {
    public static let shared = MermaidWebRenderer()

    /// Strict Content Security Policy applied to the off-screen host document.
    ///
    /// Because `mermaid.min.js` and the bridge helper are injected via
    /// `WKUserScript`, the page itself permits zero inline or external scripts.
    static let contentSecurityPolicy =
        "default-src 'none'; "
        + "script-src 'none'; "
        + "style-src 'unsafe-inline'; "
        + "img-src data:; "
        + "font-src data:; "
        + "connect-src 'none'; "
        + "frame-src 'none'; "
        + "object-src 'none'; "
        + "base-uri 'none'; "
        + "form-action 'none';"

    /// Maximum UTF-8 byte length admitted to the WebKit engine.
    static let maxDiagramBytes = 64 * 1_024

    /// Default per-diagram render timeout before the WebView process is recycled.
    static let defaultTimeout: Duration = .seconds(8)

    /// Default inactivity period before an idle WebView is torn down.
    static let defaultIdleLifetime: Duration = .seconds(30)

    private let timeout: Duration
    private let idleLifetime: Duration
    private let scriptLoader: () -> String?

    private var webView: WKWebView?
    private var isLoaded = false
    private var loadContinuations: [CheckedContinuation<Void, Error>] = []
    private var isRendering = false
    private var queueWaiters: [QueueWaiter] = []
    private var idleTask: Task<Void, Never>?
    private var activeRenderCancel: (() -> Void)?
    private var renderCounter: UInt64 = 0

    /// Exposed for unit tests to verify idle teardown and process recycling.
    private(set) var recycleCount = 0
    /// Exposed for security tests to verify that unexpected navigations are denied.
    private(set) var blockedNavigationCount = 0
    var hasActiveWebView: Bool { webView != nil }

    private final class QueueWaiter {
        let id = UUID()
        var continuation: CheckedContinuation<Bool, Never>?
        var cancelled = false
    }

    /// One-shot settlement helper so timeout, cancellation, and completion race
    /// cleanly on `@MainActor` without double-resuming a continuation.
    @MainActor
    private final class OneShot<T: Sendable> {
        private var continuation: CheckedContinuation<T, Never>?

        init(_ continuation: CheckedContinuation<T, Never>) {
            self.continuation = continuation
        }

        func resume(returning value: T) {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(returning: value)
        }
    }

    public convenience override init() {
        self.init(
            timeout: Self.defaultTimeout,
            idleLifetime: Self.defaultIdleLifetime,
            scriptLoader: Self.loadBundledMermaidScript)
    }

    init(
        timeout: Duration = MermaidWebRenderer.defaultTimeout,
        idleLifetime: Duration = MermaidWebRenderer.defaultIdleLifetime,
        scriptLoader: @escaping () -> String? = MermaidWebRenderer.loadBundledMermaidScript
    ) {
        self.timeout = timeout
        self.idleLifetime = idleLifetime
        self.scriptLoader = scriptLoader
        super.init()
    }

    // MARK: - Public API

    /// Renders `source` off the main thread in WebKit's WebContent process,
    /// rasterizes it to a `CGImage` scaled to `maxWidth` and `scale`, and crops
    /// the canvas on a background queue.
    public func renderDiagram(
        _ source: String,
        maxWidth: CGFloat,
        dark: Bool,
        scale: CGFloat = RichContentRenderer.rasterScale
    ) async -> Result<RenderedContent, RenderFailure> {
        guard RichContentRenderer.sourceFits(source, byteLimit: Self.maxDiagramBytes) else {
            return .failure(RenderFailure(reason: "Diagram too long (limit 64.0 KB)"))
        }
        guard maxWidth.isFinite, maxWidth >= 1 else {
            return .failure(RenderFailure(reason: "No room to draw a diagram"))
        }
        guard !Task.isCancelled else {
            return .failure(RenderFailure(reason: "Diagram render cancelled"))
        }

        guard await acquireTurn() else {
            return .failure(RenderFailure(reason: "Diagram render cancelled"))
        }
        defer { releaseTurn() }

        guard !Task.isCancelled else {
            return .failure(RenderFailure(reason: "Diagram render cancelled"))
        }

        let theme: DiagramTheme = dark ? .zincDark : .zincLight
        let bgHex = Self.hexColor(theme.background)
        let themeVariables = Self.themeVariables(for: theme, dark: dark)

        return await renderWithTimeout(
            source: source,
            theme: theme,
            bgHex: bgHex,
            themeVariables: themeVariables,
            maxWidth: maxWidth,
            dark: dark,
            scale: scale)
    }

    /// Evaluates a raw diagram render in the sandboxed WebView and returns the
    /// sanitized SVG string and any security probe state. Internal for security
    /// and HTML-label verification tests.
    func renderSVGForTesting(
        _ source: String,
        dark: Bool = false
    ) async -> Result<String, RenderFailure> {
        guard RichContentRenderer.sourceFits(source, byteLimit: Self.maxDiagramBytes) else {
            return .failure(RenderFailure(reason: "Diagram too long (limit 64.0 KB)"))
        }
        guard await acquireTurn() else {
            return .failure(RenderFailure(reason: "Diagram render cancelled"))
        }
        defer { releaseTurn() }

        do {
            let webView = try await ensureLoadedWebView()
            let theme: DiagramTheme = dark ? .zincDark : .zincLight
            let bgHex = Self.hexColor(theme.background)
            let themeVariables = Self.themeVariables(for: theme, dark: dark)
            let diagramID = nextDiagramID()
            let payload = try await invokeMermaidRender(
                in: webView,
                id: diagramID,
                source: source,
                backgroundHex: bgHex,
                themeVariables: themeVariables)
            return .success(payload.svg)
        } catch let failure as RenderFailure {
            return .failure(failure)
        } catch {
            return .failure(RenderFailure(reason: Self.describe(error)))
        }
    }

    /// Tears down the off-screen `WKWebView` immediately, reclaiming WebContent
    /// process memory.
    public func teardownWebView() {
        idleTask?.cancel()
        idleTask = nil
        isLoaded = false
        if let webView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.configuration.userContentController.removeAllUserScripts()
            self.webView = nil
        }
        let pending = loadContinuations
        loadContinuations.removeAll()
        for continuation in pending {
            continuation.resume(throwing: RenderFailure(reason: "Diagram renderer reset"))
        }
    }

    /// Tears down and marks a recycle event after a timeout or WebContent crash.
    func recycleWebView() {
        if webView != nil {
            recycleCount += 1
        }
        teardownWebView()
    }

    // MARK: - Theme Mapping

    /// Maps MarkDev's `DiagramTheme` palette tokens into `mermaid.js`
    /// `themeVariables` for `theme: 'base'`.
    static func themeVariables(for theme: DiagramTheme, dark: Bool) -> [String: Any] {
        let background = hexColor(theme.background)
        let foreground = hexColor(theme.foreground)
        let surface = hexColor(theme.effectiveSurface())
        let border = hexColor(theme.effectiveBorder())
        let line = hexColor(theme.effectiveLine())
        let accent = hexColor(theme.effectiveAccent())
        let secondary = hexColor(theme.effectiveTextSecondary())

        return [
            "darkMode": dark,
            "background": background,
            "mainBkg": surface,
            "primaryColor": surface,
            "primaryTextColor": foreground,
            "primaryBorderColor": border,
            "secondaryColor": background,
            "secondaryTextColor": foreground,
            "secondaryBorderColor": border,
            "tertiaryColor": surface,
            "tertiaryTextColor": secondary,
            "tertiaryBorderColor": border,
            "lineColor": line,
            "textColor": foreground,
            "nodeBorder": border,
            "clusterBkg": background,
            "clusterBorder": border,
            "defaultLinkColor": line,
            "titleColor": foreground,
            "edgeLabelBackground": background,
            // Sequence diagram tokens
            "actorBkg": surface,
            "actorBorder": border,
            "actorTextColor": foreground,
            "actorLineColor": line,
            "signalColor": line,
            "signalTextColor": foreground,
            "labelBoxBkgColor": surface,
            "labelBoxBorderColor": border,
            "labelTextColor": foreground,
            "loopTextColor": foreground,
            "noteBkgColor": surface,
            "noteBorderColor": border,
            "noteTextColor": foreground,
            // Gantt diagram tokens
            "sectionBkgColor": surface,
            "altSectionBkgColor": background,
            "sectionBkgColor2": surface,
            "gridColor": border,
            "todayLineColor": accent,
            "taskBkgColor": surface,
            "taskBorderColor": border,
            "taskTextColor": foreground,
            "taskTextDarkColor": foreground,
            "taskTextLightColor": foreground,
            "taskTextOutsideColor": foreground,
            "activeTaskBkgColor": surface,
            "activeTaskBorderColor": accent,
            "doneTaskBkgColor": background,
            "doneTaskBorderColor": border,
            "critBkgColor": surface,
            "critBorderColor": accent,
            // Typography
            "fontFamily":
                "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Helvetica Neue', sans-serif",
            "fontSize": "14px",
        ]
    }

    static func hexColor(_ color: NSColor) -> String {
        let resolved = color.usingColorSpace(.sRGB) ?? color
        let r = Int(min(max((resolved.redComponent * 255).rounded(), 0), 255))
        let g = Int(min(max((resolved.greenComponent * 255).rounded(), 0), 255))
        let b = Int(min(max((resolved.blueComponent * 255).rounded(), 0), 255))
        return String(format: "#%02x%02x%02x", r, g, b)
    }

    // MARK: - Queue & Idle Lifecycle

    private func acquireTurn() async -> Bool {
        idleTask?.cancel()
        idleTask = nil

        if !isRendering {
            isRendering = true
            return true
        }

        let waiter = QueueWaiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if waiter.cancelled || Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                waiter.continuation = continuation
                queueWaiters.append(waiter)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                waiter.cancelled = true
                if let continuation = waiter.continuation {
                    waiter.continuation = nil
                    continuation.resume(returning: false)
                }
                self?.queueWaiters.removeAll { $0.id == waiter.id }
            }
        }
    }

    private func releaseTurn() {
        while !queueWaiters.isEmpty {
            let next = queueWaiters.removeFirst()
            if next.cancelled { continue }
            if let continuation = next.continuation {
                next.continuation = nil
                continuation.resume(returning: true)
                return
            }
        }
        isRendering = false
        scheduleIdleTeardown()
    }

    private func scheduleIdleTeardown() {
        idleTask?.cancel()
        let lifetime = idleLifetime
        idleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: lifetime)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, !self.isRendering, self.queueWaiters.isEmpty else {
                return
            }
            self.teardownWebView()
        }
    }

    // MARK: - Execution with Timeout & Cropping

    private struct RenderMetrics {
        let svg: String
        let width: CGFloat
        let height: CGFloat
    }

    private func renderWithTimeout(
        source: String,
        theme: DiagramTheme,
        bgHex: String,
        themeVariables: [String: Any],
        maxWidth: CGFloat,
        dark: Bool,
        scale: CGFloat
    ) async -> Result<RenderedContent, RenderFailure> {
        let timeoutDuration = timeout

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let settled = OneShot<Result<RenderedContent, RenderFailure>>(continuation)

                let workTask = Task { @MainActor [weak self] in
                    guard let self else {
                        settled.resume(
                            returning: .failure(
                                RenderFailure(reason: "Diagram renderer deallocated")))
                        return
                    }
                    let result = await self.performSingleRender(
                        source: source,
                        theme: theme,
                        bgHex: bgHex,
                        themeVariables: themeVariables,
                        maxWidth: maxWidth,
                        scale: scale)
                    settled.resume(returning: result)
                }

                let timerTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: timeoutDuration)
                    } catch {
                        return
                    }
                    workTask.cancel()
                    self?.recycleWebView()
                    settled.resume(
                        returning: .failure(RenderFailure(reason: "Diagram render timed out")))
                }

                self.activeRenderCancel = {
                    workTask.cancel()
                    timerTask.cancel()
                    settled.resume(
                        returning: .failure(RenderFailure(reason: "Diagram render cancelled")))
                }

                Task { @MainActor [weak self] in
                    _ = await workTask.value
                    timerTask.cancel()
                    self?.activeRenderCancel = nil
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.activeRenderCancel?()
                self?.activeRenderCancel = nil
            }
        }
    }

    private func performSingleRender(
        source: String,
        theme: DiagramTheme,
        bgHex: String,
        themeVariables: [String: Any],
        maxWidth: CGFloat,
        scale: CGFloat
    ) async -> Result<RenderedContent, RenderFailure> {
        do {
            try Task.checkCancellation()
            let webView = try await ensureLoadedWebView()
            try Task.checkCancellation()

            let diagramID = nextDiagramID()
            let metrics = try await invokeMermaidRender(
                in: webView,
                id: diagramID,
                source: source,
                backgroundHex: bgHex,
                themeVariables: themeVariables)
            try Task.checkCancellation()

            let naturalWidth = max(1, metrics.width)
            let naturalHeight = max(1, metrics.height)
            guard naturalWidth.isFinite, naturalHeight.isFinite else {
                return .failure(RenderFailure(reason: "Could not measure diagram bounds"))
            }

            let columnFit = min(
                1,
                min(
                    maxWidth / naturalWidth,
                    RichContentRenderer.maxDrawnLength / max(naturalWidth, naturalHeight)))
            let targetSize = CGSize(
                width: max(1, naturalWidth * columnFit),
                height: max(1, naturalHeight * columnFit))

            guard let pixels = RichContentRenderer.fittedPixelDimensions(
                for: targetSize, scale: scale)
            else {
                return .failure(RenderFailure(reason: "Could not rasterise diagram"))
            }

            let frameSize = CGSize(width: ceil(targetSize.width), height: ceil(targetSize.height))
            webView.frame = CGRect(origin: .zero, size: frameSize)

            try await prepareStageForSnapshot(
                in: webView,
                width: targetSize.width,
                height: targetSize.height,
                backgroundHex: bgHex)
            try Task.checkCancellation()

            let snapshotConfig = WKSnapshotConfiguration()
            snapshotConfig.rect = CGRect(origin: .zero, size: frameSize)
            snapshotConfig.snapshotWidth = NSNumber(value: Double(pixels.width))
            snapshotConfig.afterScreenUpdates = true

            let snapshotImage = try await webView.takeSnapshot(configuration: snapshotConfig)
            try Task.checkCancellation()

            var proposed = CGRect(origin: .zero, size: snapshotImage.size)
            guard let cgImage = snapshotImage.cgImage(
                forProposedRect: &proposed, context: nil, hints: nil)
            else {
                return .failure(RenderFailure(reason: "Could not capture diagram bitmap"))
            }

            let backgroundColor = theme.background.cgColor
            let pixelWidth = pixels.width
            let pixelHeight = pixels.height

            let cropped = await Task.detached(priority: .userInitiated) {
                RichContentRenderer.cropDiagramImage(
                    cgImage,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight,
                    background: backgroundColor,
                    originalSize: targetSize,
                    originalFit: columnFit,
                    maxWidth: maxWidth)
            }.value

            try Task.checkCancellation()

            guard let rendered = cropped else {
                return .failure(RenderFailure(reason: "Could not rasterise diagram"))
            }
            return .success(rendered)
        } catch is CancellationError {
            return .failure(RenderFailure(reason: "Diagram render cancelled"))
        } catch let failure as RenderFailure {
            return .failure(failure)
        } catch {
            return .failure(RenderFailure(reason: Self.describe(error)))
        }
    }

    // MARK: - WebView Setup & JS Bridge

    private func ensureLoadedWebView() async throws -> WKWebView {
        if let webView, isLoaded {
            return webView
        }

        if let existing = webView {
            try await waitForLoad(of: existing)
            return existing
        }

        guard let mermaidSource = scriptLoader() else {
            throw RenderFailure(reason: "Bundled mermaid.js resource is missing")
        }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all

        let userContentController = WKUserContentController()
        userContentController.addUserScript(
            WKUserScript(
                source: mermaidSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        userContentController.addUserScript(
            WKUserScript(
                source: Self.bridgeScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        configuration.userContentController = userContentController

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.setValue(false, forKey: "drawsBackground")

        self.webView = view
        self.isLoaded = false

        view.loadHTMLString(Self.hostHTML, baseURL: nil)
        try await waitForLoad(of: view)
        return view
    }

    private func waitForLoad(of webView: WKWebView) async throws {
        if isLoaded { return }
        try await withCheckedThrowingContinuation { continuation in
            if isLoaded {
                continuation.resume()
                return
            }
            loadContinuations.append(continuation)
        }
    }

    private func invokeMermaidRender(
        in webView: WKWebView,
        id: String,
        source: String,
        backgroundHex: String,
        themeVariables: [String: Any]
    ) async throws -> RenderMetrics {
        let arguments: [String: Any] = [
            "id": id,
            "source": source,
            "background": backgroundHex,
            "themeVariables": themeVariables,
        ]
        let raw = try await webView.callAsyncJavaScript(
            "return await window.__markdevRenderMermaid(id, source, background, themeVariables);",
            arguments: arguments,
            in: nil,
            contentWorld: .page)

        guard let dict = raw as? [String: Any] else {
            throw RenderFailure(reason: "Diagram engine returned an unexpected response")
        }
        if let errorMessage = dict["error"] as? String, !errorMessage.isEmpty {
            throw RenderFailure(reason: Self.cleanErrorMessage(errorMessage))
        }
        guard let svg = dict["svg"] as? String,
            let width = (dict["width"] as? NSNumber)?.doubleValue,
            let height = (dict["height"] as? NSNumber)?.doubleValue,
            width.isFinite, height.isFinite, width > 0, height > 0
        else {
            throw RenderFailure(reason: "Diagram produced empty output")
        }
        return RenderMetrics(svg: svg, width: CGFloat(width), height: CGFloat(height))
    }

    private func prepareStageForSnapshot(
        in webView: WKWebView,
        width: CGFloat,
        height: CGFloat,
        backgroundHex: String
    ) async throws {
        _ = try await webView.callAsyncJavaScript(
            "return await window.__markdevPrepareStage(width, height, background);",
            arguments: [
                "width": Double(width),
                "height": Double(height),
                "background": backgroundHex,
            ],
            in: nil,
            contentWorld: .page)
    }

    private func nextDiagramID() -> String {
        renderCounter &+= 1
        return "markdev-mermaid-\(renderCounter)"
    }

    private static func loadBundledMermaidScript() -> String? {
        let bundles = [Bundle(for: MermaidWebRenderer.self), Bundle.main]
        for bundle in bundles {
            if let url = bundle.url(forResource: "mermaid.min", withExtension: "js"),
                let text = try? String(contentsOf: url, encoding: .utf8)
            {
                return text
            }
            if let url = bundle.url(
                forResource: "mermaid.min", withExtension: "js", subdirectory: "Mermaid"),
                let text = try? String(contentsOf: url, encoding: .utf8)
            {
                return text
            }
        }
        return nil
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? RenderFailure { return failure.reason }
        return cleanErrorMessage(error.localizedDescription)
    }

    private static func cleanErrorMessage(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "Could not render diagram" }
        return singleLine.count > 120 ? String(singleLine.prefix(120)) + "…" : singleLine
    }

    private static let hostHTML = """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">
        <style>
        html, body {
            margin: 0;
            padding: 0;
            overflow: hidden;
            -webkit-font-smoothing: antialiased;
        }
        #stage {
            display: inline-block;
            margin: 0;
            padding: 0;
        }
        #stage svg {
            display: block;
            max-width: none !important;
        }
        #stage code {
            font-family: ui-monospace, 'SF Mono', Menlo, monospace;
            font-size: 0.9em;
        }
        </style>
        </head>
        <body>
        <div id="stage"></div>
        </body>
        </html>
        """

    private static let bridgeScript = """
        (function() {
            window.__markdevRenderMermaid = async function(id, source, background, themeVariables) {
                try {
                    if (typeof mermaid === 'undefined') {
                        return { error: 'mermaid.js failed to load' };
                    }
                    document.documentElement.style.background = background;
                    document.body.style.background = background;

                    mermaid.initialize({
                        startOnLoad: false,
                        securityLevel: 'strict',
                        htmlLabels: true,
                        flowchart: { htmlLabels: true },
                        maxTextSize: 65536,
                        theme: 'base',
                        themeVariables: themeVariables
                    });

                    var stage = document.getElementById('stage');
                    stage.innerHTML = '';

                    var rendered = await mermaid.render(id, source);
                    stage.innerHTML = rendered.svg;

                    var svgEl = stage.querySelector('svg');
                    if (!svgEl) {
                        return { error: 'Diagram produced no SVG element' };
                    }

                    // Measure natural dimensions from viewBox, attributes, or bounding box.
                    var width = 0;
                    var height = 0;
                    var vb = svgEl.viewBox && svgEl.viewBox.baseVal;
                    if (vb && vb.width > 0 && vb.height > 0) {
                        width = vb.width;
                        height = vb.height;
                    } else {
                        var rect = svgEl.getBoundingClientRect();
                        width = rect.width;
                        height = rect.height;
                        if (!(width > 0 && height > 0) && typeof svgEl.getBBox === 'function') {
                            var bbox = svgEl.getBBox();
                            width = bbox.width;
                            height = bbox.height;
                        }
                    }

                    if (!(width > 0 && height > 0)) {
                        return { error: 'Diagram measured empty bounds' };
                    }

                    return {
                        svg: rendered.svg,
                        width: width,
                        height: height
                    };
                } catch (err) {
                    var msg = (err && err.message) ? String(err.message) : String(err);
                    return { error: msg };
                }
            };

            window.__markdevPrepareStage = function(width, height, background) {
                return new Promise(function(resolve) {
                    document.documentElement.style.background = background;
                    document.body.style.background = background;
                    var stage = document.getElementById('stage');
                    stage.style.width = width + 'px';
                    stage.style.height = height + 'px';
                    var svgEl = stage.querySelector('svg');
                    if (svgEl) {
                        svgEl.style.width = width + 'px';
                        svgEl.style.height = height + 'px';
                        svgEl.setAttribute('width', String(width));
                        svgEl.setAttribute('height', String(height));
                    }
                    requestAnimationFrame(function() {
                        requestAnimationFrame(function() {
                            resolve(true);
                        });
                    });
                });
            };
        })();
        """
}

// MARK: - WKNavigationDelegate & WKUIDelegate

extension MermaidWebRenderer: WKNavigationDelegate, WKUIDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        let isInitialBlankLoad =
            navigationAction.navigationType == .other
            && navigationAction.targetFrame?.isMainFrame == true
            && (navigationAction.request.url == nil
                || navigationAction.request.url?.absoluteString == "about:blank")
        if isInitialBlankLoad {
            return .allow
        }
        blockedNavigationCount += 1
        return .cancel
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isLoaded = true
        let pending = loadContinuations
        loadContinuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    public func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        guard webView === self.webView else { return }
        let pending = loadContinuations
        loadContinuations.removeAll()
        for continuation in pending {
            continuation.resume(throwing: error)
        }
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        guard webView === self.webView else { return }
        let pending = loadContinuations
        loadContinuations.removeAll()
        for continuation in pending {
            continuation.resume(throwing: error)
        }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        recycleWebView()
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        blockedNavigationCount += 1
        return nil
    }
}

#endif
