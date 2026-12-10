//
//  MermaidWebRendererTests.swift
//  MarkDevKitTests
//
//  Verifies the sandboxed offline mermaid.js WebKit renderer, Gantt and
//  formatted HTML label rendering, strict CSP/security isolation, async
//  deduplication, cancellation, timeout recycling, idle teardown, and
//  prefetch cancellation.
//

import AppKit
import BeautifulMermaid
import XCTest

@testable import MarkDevKit

@MainActor
private final class ControlledMermaidWebRenderer: MermaidWebRendering {
    private(set) var callCount = 0
    private(set) var cancelledCount = 0
    private var continuations: [CheckedContinuation<Result<RenderedContent, RenderFailure>, Never>] =
        []
    var immediateResult: Result<RenderedContent, RenderFailure>?

    func renderDiagram(
        _ source: String,
        maxWidth: CGFloat,
        dark: Bool,
        scale: CGFloat
    ) async -> Result<RenderedContent, RenderFailure> {
        callCount += 1
        if let immediateResult {
            return immediateResult
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelledCount += 1
                if !self.continuations.isEmpty {
                    let cont = self.continuations.removeFirst()
                    cont.resume(returning: .failure(RenderFailure(reason: "Cancelled")))
                }
            }
        }
    }

    func finishNext(with result: Result<RenderedContent, RenderFailure>) {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(returning: result)
    }

    static func sampleBitmap(width: Int = 80, height: Int = 40) -> RenderedContent {
        let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue)!
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = context.makeImage()!
        return RenderedContent(cgImage: cgImage, size: CGSize(width: width / 2, height: height / 2))
    }
}

@MainActor
final class MermaidWebRendererTests: XCTestCase {

    // MARK: - Gantt & Standard Diagram Types

    func testGanttDiagramRendersInLightAndDarkMode() async {
        let renderer = MermaidWebRenderer()
        defer { renderer.teardownWebView() }

        let gantt = """
            gantt
              title Product Roadmap
              dateFormat YYYY-MM-DD
              axisFormat %b %d
              section Planning
              Architecture :a1, 2026-01-01, 14d
              section Execution
              Implementation :after a1, 21d
            """

        for dark in [false, true] {
            let result = await renderer.renderDiagram(gantt, maxWidth: 600, dark: dark, scale: 2.0)
            switch result {
            case .success(let content):
                XCTAssertGreaterThan(content.size.width, 40)
                XCTAssertGreaterThan(content.size.height, 40)
                XCTAssertLessThanOrEqual(content.size.width, 600.5)
                XCTAssertNotNil(content.cgImage)
            case .failure(let failure):
                XCTFail("Gantt diagram should render (dark=\(dark)): \(failure.reason)")
            }
        }
    }

    func testStandardMermaidDiagramTypesRender() async {
        let renderer = MermaidWebRenderer()
        defer { renderer.teardownWebView() }

        let samples: [(String, String)] = [
            ("flowchart", "flowchart LR\n  A[Start] --> B[End]"),
            ("sequence", "sequenceDiagram\n  Alice->>Bob: Hello\n  Bob-->>Alice: Hi"),
            ("class", "classDiagram\n  Animal <|-- Duck\n  Animal : +int age"),
            ("state", "stateDiagram-v2\n  [*] --> Active\n  Active --> [*]"),
            ("er", "erDiagram\n  USER ||--o{ ORDER : places"),
        ]

        for (name, source) in samples {
            let result = await renderer.renderDiagram(source, maxWidth: 500, dark: false, scale: 2.0)
            switch result {
            case .success(let content):
                XCTAssertGreaterThan(content.size.width, 20, "\(name) width")
                XCTAssertGreaterThan(content.size.height, 20, "\(name) height")
            case .failure(let failure):
                XCTFail("\(name) should render: \(failure.reason)")
            }
        }
    }

    // MARK: - Quoted & Unquoted HTML Labels

    func testQuotedAndUnquotedHTMLLabelsRenderWithFormatting() async {
        let renderer = MermaidWebRenderer()
        defer { renderer.teardownWebView() }

        let source = """
            flowchart LR
              A[<b>Work</b> <code>work</code><br/>Unquoted] --> B["<b>Quoted</b> (<code>q</code>)<br/>Line 2"]
            """

        switch await renderer.renderSVGForTesting(source, dark: false) {
        case .success(let svg):
            XCTAssertTrue(svg.contains("<svg"), "expected SVG output")
            XCTAssertTrue(svg.contains("<b>Work</b>"), "unquoted bold label should be preserved")
            XCTAssertTrue(svg.contains("<code>work</code>"), "unquoted code label should be preserved")
            XCTAssertTrue(svg.contains("<b>Quoted</b>"), "quoted bold label should be preserved")
            XCTAssertTrue(svg.contains("<code>q</code>"), "quoted code label should be preserved")
        case .failure(let failure):
            XCTFail("HTML-labeled flowchart should render: \(failure.reason)")
        }
    }

    // MARK: - Security & Sandboxing

    func testStrictContentSecurityPolicyBlocksScriptsAndNetwork() {
        let csp = MermaidWebRenderer.contentSecurityPolicy
        XCTAssertTrue(csp.contains("default-src 'none'"))
        XCTAssertTrue(csp.contains("script-src 'none'"))
        XCTAssertTrue(csp.contains("connect-src 'none'"))
        XCTAssertTrue(csp.contains("frame-src 'none'"))
        XCTAssertTrue(csp.contains("object-src 'none'"))
    }

    func testUntrustedScriptEventHandlersAndClickCallbacksAreNeutralized() async {
        let renderer = MermaidWebRenderer()
        defer { renderer.teardownWebView() }

        let malicious = """
            flowchart LR
              A["<script>window.__pwned=true</script><img src=https://example.com/pixel.png onerror='window.__pwned=true'>SafeNode"] --> B["Normal"]
              click A "javascript:window.__pwned=true" "tooltip"
            """

        switch await renderer.renderSVGForTesting(malicious, dark: true) {
        case .success(let svg):
            XCTAssertTrue(svg.contains("SafeNode"), "safe label text should still render")
            XCTAssertFalse(svg.lowercased().contains("<script"), "script tags must be stripped")
            XCTAssertFalse(svg.lowercased().contains("onerror"), "inline event handlers must be stripped")
            XCTAssertFalse(svg.lowercased().contains("javascript:"), "javascript: callbacks must be blocked")
            XCTAssertEqual(renderer.blockedNavigationCount, 0)
        case .failure(let failure):
            XCTFail("sanitized diagram should still render safely: \(failure.reason)")
        }
    }

    // MARK: - Theme Mapping

    func testDiagramThemeTokensMapToMermaidThemeVariables() {
        let lightVars = MermaidWebRenderer.themeVariables(for: .zincLight, dark: false)
        let darkVars = MermaidWebRenderer.themeVariables(for: .zincDark, dark: true)

        XCTAssertEqual(lightVars["darkMode"] as? Bool, false)
        XCTAssertEqual(darkVars["darkMode"] as? Bool, true)
        XCTAssertNotEqual(
            lightVars["background"] as? String,
            darkVars["background"] as? String,
            "light and dark palettes must map to distinct backgrounds")
        XCTAssertNotEqual(
            lightVars["primaryTextColor"] as? String,
            darkVars["primaryTextColor"] as? String,
            "light and dark palettes must map to distinct foreground text colors")
        XCTAssertNotNil(darkVars["taskBkgColor"] as? String)
        XCTAssertNotNil(darkVars["gridColor"] as? String)
    }

    // MARK: - Limits, Timeout Recycling, and Idle Teardown

    func testOversizedInputIsRejectedBeforeWebKit() async {
        let renderer = MermaidWebRenderer()
        defer { renderer.teardownWebView() }

        let oversized = "flowchart LR\n" + String(repeating: "A-->B\n", count: 12_000)
        XCTAssertGreaterThan(oversized.utf8.count, MermaidWebRenderer.maxDiagramBytes)

        let result = await renderer.renderDiagram(oversized, maxWidth: 500, dark: false)
        guard case .failure(let failure) = result else {
            return XCTFail("oversized diagram should fail")
        }
        XCTAssertTrue(failure.reason.contains("64.0 KB"), failure.reason)
        XCTAssertFalse(
            renderer.hasActiveWebView,
            "rejecting an oversized input must not spin up a WKWebView")
    }

    func testIdleWebViewTearsDownAfterInactivityWindow() async {
        let renderer = MermaidWebRenderer(
            timeout: .seconds(8),
            idleLifetime: .milliseconds(150))
        defer { renderer.teardownWebView() }

        _ = await renderer.renderDiagram("flowchart LR\n  A --> B", maxWidth: 400, dark: false)
        XCTAssertTrue(renderer.hasActiveWebView, "WebView should exist right after a render")

        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(
            renderer.hasActiveWebView,
            "idle WebView should tear down after the inactivity window")
    }

    func testTimeoutRecyclesWebViewProcess() async {
        let renderer = MermaidWebRenderer(
            timeout: .milliseconds(100),
            idleLifetime: .seconds(30),
            scriptLoader: {
                // Simulate a hung mermaid.render promise that never resolves.
                "window.mermaid = { initialize: function(){}, render: function() { return new Promise(function(){}); } };"
            })
        defer { renderer.teardownWebView() }

        let result = await renderer.renderDiagram("flowchart LR\n  A --> B", maxWidth: 400, dark: false)
        guard case .failure(let failure) = result else {
            return XCTFail("hung render should time out")
        }
        XCTAssertTrue(failure.reason.lowercased().contains("timed out"), failure.reason)
        XCTAssertGreaterThanOrEqual(renderer.recycleCount, 1, "timeout must recycle the WebView")
        XCTAssertFalse(renderer.hasActiveWebView, "recycled WebView should be torn down")
    }

    // MARK: - RichContentRenderer Deduplication, Cancellation & Budget

    func testDiagramAsyncDeduplicatesConcurrentRequestsAndRespectsPartialCancellation() async {
        let fake = ControlledMermaidWebRenderer()
        let renderer = RichContentRenderer(mermaidWebRenderer: fake)
        let source = "flowchart LR\n  A --> B"

        let first = Task { @MainActor in
            await renderer.diagramAsync(source, maxWidth: 400, dark: false, scale: 2.0)
        }
        let second = Task { @MainActor in
            await renderer.diagramAsync(source, maxWidth: 400, dark: false, scale: 2.0)
        }

        await Task.yield()
        XCTAssertEqual(fake.callCount, 1, "concurrent identical requests must coalesce")

        first.cancel()
        await Task.yield()
        XCTAssertEqual(
            fake.cancelledCount, 0,
            "cancelling one waiter must not cancel the shared render while another waiter remains")

        fake.finishNext(with: .success(ControlledMermaidWebRenderer.sampleBitmap()))
        let secondResult = await second.value
        guard case .success = secondResult else {
            return XCTFail("remaining waiter should receive the rendered diagram")
        }
        XCTAssertNotNil(renderer.cachedDiagram(source, maxWidth: 400, dark: false, scale: 2.0))
    }

    func testDiagramAsyncCancelsUnderlyingWorkWhenLastWaiterCancels() async {
        let fake = ControlledMermaidWebRenderer()
        let renderer = RichContentRenderer(mermaidWebRenderer: fake)
        let source = "gantt\n  title Cancel\n  section S\n  T :a1, 2026-01-01, 5d"

        let task = Task { @MainActor in
            await renderer.diagramAsync(source, maxWidth: 400, dark: false, scale: 2.0)
        }

        await Task.yield()
        XCTAssertEqual(fake.callCount, 1)

        task.cancel()
        _ = await task.value
        await Task.yield()
        XCTAssertEqual(fake.cancelledCount, 1, "cancelling the sole waiter must cancel the render")
        XCTAssertNil(
            renderer.cachedDiagram(source, maxWidth: 400, dark: false, scale: 2.0),
            "cancelled render must not pollute the cache")
    }

    func testDiagramAsyncHonorsPixelBudgetEviction() async {
        let fake = ControlledMermaidWebRenderer()
        fake.immediateResult = .success(ControlledMermaidWebRenderer.sampleBitmap(width: 100, height: 100))
        // Each 100x100 bitmap is 10,000 pixels; a 15,000-pixel budget holds at most one.
        let renderer = RichContentRenderer(pixelBudget: 15_000, mermaidWebRenderer: fake)

        _ = await renderer.diagramAsync("flowchart LR\n  A --> B", maxWidth: 400, dark: false)
        _ = await renderer.diagramAsync("flowchart LR\n  C --> D", maxWidth: 400, dark: false)

        XCTAssertLessThanOrEqual(renderer.cachedPixels, renderer.pixelBudget)
        XCTAssertEqual(renderer.cacheInventoryForTesting.successes, 1)
    }

    // MARK: - ContentPrefetcher Async Cancellation

    func testPrefetcherCancelsInFlightAsyncDiagramWhenOwnerChangesDocument() async {
        let fake = ControlledMermaidWebRenderer()
        let renderer = RichContentRenderer(mermaidWebRenderer: fake)
        let prefetcher = ContentPrefetcher(renderer: renderer)
        let owner = ContentPrefetcher.Owner()
        let context = RenderContext(width: 500, dark: false, mathFontSize: 16, textColor: .black)
        let block = RenderedBlock(kind: .diagram, source: "gantt\n  title Prefetch\n  section A\n  T :2026-01-01, 2d")

        prefetcher.warmDocument([block], owner: owner, in: nil, using: context)
        let stepTask = Task { @MainActor in
            await prefetcher.stepAsync()
        }

        await Task.yield()
        XCTAssertEqual(fake.callCount, 1)

        // Replacing the owner's document must cancel the in-flight diagram job.
        prefetcher.warmDocument([], owner: owner, in: nil, using: context)
        _ = await stepTask.value
        await Task.yield()

        XCTAssertEqual(fake.cancelledCount, 1, "replacing the owner's document must cancel pending diagram render")
        XCTAssertEqual(prefetcher.warmed, 0)
    }
}
