//
//  main.swift
//  MarkDevBench
//
//  Standalone Release Swift benchmark runner linked against shipping MarkDevKit
//  and Release libmarkdev.a via the public API (no @testable import, no XCTest).
//

import AppKit
import Foundation
import MarkDevKit

private struct ScenarioResult: Codable {
    let name: String
    let samplesMs: [Double]
    let minMs: Double
    let medianMs: Double
    let meanMs: Double
    let p95Ms: Double
    let maxMs: Double
    let ratio: Double?
    let metadata: [String: Double]?

    enum CodingKeys: String, CodingKey {
        case name
        case samplesMs = "samples_ms"
        case minMs = "min_ms"
        case medianMs = "median_ms"
        case meanMs = "mean_ms"
        case p95Ms = "p95_ms"
        case maxMs = "max_ms"
        case ratio
        case metadata
    }
}

private struct BenchReport: Codable {
    let schemaVersion: Int
    let configuration: String
    let abiVersion: UInt32
    let scenarios: [String: ScenarioResult]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case configuration
        case abiVersion = "abi_version"
        case scenarios
    }
}

private func summarize(
    name: String,
    samplesSec: [TimeInterval],
    ratio: Double? = nil,
    metadata: [String: Double]? = nil
) -> ScenarioResult {
    let ms = samplesSec.map { $0 * 1000.0 }
    let sorted = ms.sorted()
    let count = sorted.count
    let minVal = sorted.first ?? 0
    let maxVal = sorted.last ?? 0
    let meanVal = count > 0 ? ms.reduce(0, +) / Double(count) : 0
    let medianVal: Double
    if count == 0 {
        medianVal = 0
    } else if count % 2 == 1 {
        medianVal = sorted[count / 2]
    } else {
        medianVal = (sorted[count / 2 - 1] + sorted[count / 2]) / 2.0
    }
    let p95Index = count > 0 ? min(count - 1, Int(ceil(Double(count) * 0.95)) - 1) : 0
    let p95Val = count > 0 ? sorted[p95Index] : 0
    return ScenarioResult(
        name: name,
        samplesMs: ms,
        minMs: minVal,
        medianMs: medianVal,
        meanMs: meanVal,
        p95Ms: p95Val,
        maxMs: maxVal,
        ratio: ratio,
        metadata: metadata
    )
}

private func largeDocument(lines: Int) -> String {
    var out: [String] = []
    out.reserveCapacity(lines)
    var i = 0
    while out.count < lines {
        out.append("## Section \(i)")
        out.append("")
        out.append("Body with **bold**, *italic*, `code`, and [[Wiki Link \(i)]].")
        out.append("Tagged #section\(i) and ==highlighted== for good measure.")
        out.append("")
        out.append("- [ ] task \(i)")
        out.append("- item with [a link](https://example.com/\(i))")
        out.append("")
        out.append("```swift")
        out.append("let value\(i) = \(i)")
        out.append("```")
        out.append("")
        out.append("> [!NOTE]")
        out.append("> A callout in section \(i).")
        out.append("")
        i += 1
    }
    return out.prefix(lines).joined(separator: "\n")
}

private func tableDocument(lines: Int) -> String {
    var out: [String] = []
    out.reserveCapacity(lines)
    var i = 0
    while out.count < lines {
        out.append("## Section \(i)")
        out.append("")
        out.append("| Concern | Details | Owner |")
        out.append("|---|:---:|---:|")
        out.append("| Local dependencies \(i) | `compose.yml` provides **Postgres** | platform |")
        out.append("| Container engine | podman is the default, docker is the fallback | core |")
        out.append("| Secrets | Google Cloud Secret Manager | security |")
        out.append("")
        i += 1
    }
    return out.prefix(lines).joined(separator: "\n")
}

private func proseDocument(lines: Int) -> String {
    (0..<lines)
        .map { i in
            i % 3 == 2
                ? ""
                : "This is an ordinary sentence of prose numbered \(i) with no markup in it."
        }
        .joined(separator: "\n")
}

private func documentWithFormulas(_ count: Int) -> String {
    var out = "Opening paragraph.\n\n"
    for index in 0..<count {
        out += "Paragraph \(index) of ordinary prose.\n\n$$\nx_{\(index)} = \(index)\n$$\n\n"
    }
    return out
}

private func tableAndMathDocument(lines: Int) -> String {
    var out: [String] = []
    out.reserveCapacity(lines)
    var i = 0
    while out.count < lines {
        out.append("## Section \(i)")
        out.append("")
        out.append("Inline math $x_{\(i)}^2 + y_{\(i)}^2 = r_{\(i)}^2$ beside **bold** and `code`.")
        out.append("")
        out.append("| Metric | Formula | Value |")
        out.append("|---|:---:|---:|")
        out.append("| Row \(i) | $a_{\(i)} + b_{\(i)}$ | \(i) |")
        out.append("| Status | ok | 100% |")
        out.append("")
        out.append("> [!NOTE]- Foldable callout \(i)")
        out.append("> Body line inside callout \(i).")
        out.append("")
        i += 1
    }
    return out.prefix(lines).joined(separator: "\n")
}

@MainActor
private func hostedEditor() -> (MarkdownTextView, NSWindow, ContentPrefetcher) {
    let prefetcher = ContentPrefetcher(renderer: RichContentRenderer())
    let view = MarkdownTextView.make()
    view.contentPrefetcher = prefetcher
    let scrollView = ScrollingTextView.scrollView(hosting: view)
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 700, height: 400),
        styleMask: [.titled, .resizable],
        backing: .buffered,
        defer: false
    )
    scrollView.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
    scrollView.autoresizingMask = [.width, .height]
    window.contentView?.addSubview(scrollView)
    window.contentView?.layoutSubtreeIfNeeded()
    return (view, window, prefetcher)
}

private func measureSamples(iterations: Int = 7, _ body: () -> Void) -> [TimeInterval] {
    var samples: [TimeInterval] = []
    samples.reserveCapacity(iterations)
    for _ in 0..<iterations {
        let start = CFAbsoluteTimeGetCurrent()
        body()
        samples.append(CFAbsoluteTimeGetCurrent() - start)
    }
    return samples
}

private func measureColdSamples(
    attempts: Int = 5,
    setUp: () -> Void = {},
    _ body: () -> Void
) -> [TimeInterval] {
    var samples: [TimeInterval] = []
    samples.reserveCapacity(attempts)
    for _ in 0..<attempts {
        setUp()
        let start = CFAbsoluteTimeGetCurrent()
        body()
        samples.append(CFAbsoluteTimeGetCurrent() - start)
    }
    return samples
}

@MainActor
private func runAllScenarios() -> BenchReport {
    var results: [String: ScenarioResult] = [:]

    // 1. Release Rust parse via Swift FFI
    let rich10k = largeDocument(lines: 10_000)
    let parseSamples = measureSamples(iterations: 9) {
        _ = ParsedDocument.parse(rich10k)
    }
    results["parse_10k_lines"] = summarize(name: "parse_10k_lines", samplesSec: parseSamples)

    // 2. Warm decision cost over 400 formulas
    do {
        let (view, window, prefetcher) = hostedEditor()
        defer { withExtendedLifetime(window) {} }
        _ = view.setMarkdown(documentWithFormulas(400))
        view.prefetchRenderedContent()
        while prefetcher.step() {}

        let rounds = 1_000
        let batchSamples = measureSamples(iterations: 7) {
            for _ in 0..<rounds { view.prefetchRenderedContent() }
        }
        let perDecision = batchSamples.map { $0 / Double(rounds) }
        results["warm_decision_400_formulas"] = summarize(
            name: "warm_decision_400_formulas",
            samplesSec: perDecision
        )
    }

    // 3. Warm decision scaling (200 vs 800 formulas)
    do {
        let (small, smallWindow, smallPrefetcher) = hostedEditor()
        let (large, largeWindow, largePrefetcher) = hostedEditor()
        defer { withExtendedLifetime((smallWindow, largeWindow)) {} }
        _ = small.setMarkdown(documentWithFormulas(200))
        _ = large.setMarkdown(documentWithFormulas(800))
        small.prefetchRenderedContent()
        large.prefetchRenderedContent()
        while smallPrefetcher.step() {}
        while largePrefetcher.step() {}

        let smallSamples = measureSamples(iterations: 5) {
            for _ in 0..<200 { small.prefetchRenderedContent() }
        }
        let largeSamples = measureSamples(iterations: 5) {
            for _ in 0..<200 { large.prefetchRenderedContent() }
        }
        let ratio = (largeSamples.min() ?? 0) / max(smallSamples.min() ?? 1e-9, 1e-9)
        results["warm_decision_scaling_4x"] = summarize(
            name: "warm_decision_scaling_4x",
            samplesSec: largeSamples,
            ratio: ratio
        )
    }

    // 4. Steady-state keystroke on 10k lines
    do {
        let view = MarkdownTextView.make()
        _ = view.setMarkdown(rich10k)
        view.flushPendingParse()
        view.setSelectedRange(NSRange(location: 0, length: 0))

        let cycleSamples = measureSamples(iterations: 9) {
            view.insertText("x", replacementRange: view.selectedRange())
        }
        let parseBest = parseSamples.min() ?? 0
        let editorSamples = cycleSamples.map { max(0, $0 - parseBest) }
        results["keystroke_10k_lines"] = summarize(
            name: "keystroke_10k_lines",
            samplesSec: editorSamples,
            metadata: ["total_median_ms": summarize(name: "tmp", samplesSec: cycleSamples).medianMs]
        )
    }

    // 5. Cold first keystroke on 10k lines
    do {
        var view = MarkdownTextView.make()
        let firstSamples = measureColdSamples(attempts: 5, setUp: {
            view = MarkdownTextView.make()
            _ = view.setMarkdown(rich10k)
            view.flushPendingParse()
            view.setSelectedRange(NSRange(location: 0, length: 0))
        }) {
            view.insertText("x", replacementRange: view.selectedRange())
        }
        let parseBest = parseSamples.min() ?? 0
        let editorSamples = firstSamples.map { max(0, $0 - parseBest) }
        results["first_keystroke_10k_lines"] = summarize(
            name: "first_keystroke_10k_lines",
            samplesSec: editorSamples,
            metadata: ["total_median_ms": summarize(name: "tmp", samplesSec: firstSamples).medianMs]
        )
    }

    // 6. Opening table-heavy document (2.5k vs 10k)
    do {
        let small = tableDocument(lines: 2_500)
        let large = tableDocument(lines: 10_000)
        _ = MarkdownTextView.make().setMarkdown(tableDocument(lines: 100))

        let smallSamples = measureColdSamples(attempts: 3, setUp: {
            SyntaxHighlighter.shared.removeAllCachedSpans()
        }) {
            let view = MarkdownTextView.make()
            view.frame = NSRect(x: 0, y: 0, width: 700, height: 900)
            _ = view.setMarkdown(small)
        }
        let largeSamples = measureColdSamples(attempts: 3, setUp: {
            SyntaxHighlighter.shared.removeAllCachedSpans()
        }) {
            let view = MarkdownTextView.make()
            view.frame = NSRect(x: 0, y: 0, width: 700, height: 900)
            _ = view.setMarkdown(large)
        }
        let ratio = (largeSamples.min() ?? 0) / max(smallSamples.min() ?? 1e-9, 1e-9)
        results["open_table_heavy_10k_lines"] = summarize(
            name: "open_table_heavy_10k_lines",
            samplesSec: largeSamples,
            ratio: ratio
        )
    }

    // 7. Keystroke in table-heavy document (2.5k vs 10k)
    do {
        func measureTableKeystrokes(lines: Int) -> [TimeInterval] {
            let view = MarkdownTextView.make()
            view.frame = NSRect(x: 0, y: 0, width: 700, height: 900)
            _ = view.setMarkdown(tableDocument(lines: lines))
            view.flushPendingParse()
            view.setSelectedRange(NSRange(location: 0, length: 0))
            return measureSamples(iterations: 8) {
                view.insertText("x", replacementRange: NSRange(location: 0, length: 0))
                view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            }
        }
        let smallSamples = measureTableKeystrokes(lines: 2_500)
        let largeSamples = measureTableKeystrokes(lines: 10_000)
        let ratio = (largeSamples.min() ?? 0) / max(smallSamples.min() ?? 1e-9, 1e-9)
        results["keystroke_table_heavy_10k_lines"] = summarize(
            name: "keystroke_table_heavy_10k_lines",
            samplesSec: largeSamples,
            ratio: ratio
        )
    }

    // 8. Opening rich 10k-line document (2.5k vs 10k)
    do {
        let small = largeDocument(lines: 2_500)
        _ = MarkdownTextView.make().setMarkdown(largeDocument(lines: 100))

        let smallSamples = measureColdSamples(attempts: 3, setUp: {
            SyntaxHighlighter.shared.removeAllCachedSpans()
        }) {
            _ = MarkdownTextView.make().setMarkdown(small)
        }
        let largeSamples = measureColdSamples(attempts: 3, setUp: {
            SyntaxHighlighter.shared.removeAllCachedSpans()
        }) {
            _ = MarkdownTextView.make().setMarkdown(rich10k)
        }
        let ratio = (largeSamples.min() ?? 0) / max(smallSamples.min() ?? 1e-9, 1e-9)
        results["open_rich_10k_lines"] = summarize(
            name: "open_rich_10k_lines",
            samplesSec: largeSamples,
            ratio: ratio
        )
    }

    // 9. Typing in plain prose (incremental shift fast path)
    do {
        let view = MarkdownTextView.make()
        _ = view.setMarkdown(proseDocument(lines: 10_000))
        view.flushPendingParse()
        let text = view.markdown as NSString
        let anchor = text.range(of: "numbered 300 ")
        precondition(anchor.location != NSNotFound, "prose fixture missing anchor")
        view.setSelectedRange(NSRange(location: anchor.location + 5, length: 0))

        let before = view.parseStatistics
        let keystrokeSamples = measureSamples(iterations: 9) {
            view.insertText("x", replacementRange: view.selectedRange())
        }
        let after = view.parseStatistics
        precondition(after.resyncs == before.resyncs, "Rust/Swift text copies drifted")
        precondition(after.shifted > before.shifted, "plain prose keystroke did not shift")

        results["prose_keystroke_10k_lines"] = summarize(
            name: "prose_keystroke_10k_lines",
            samplesSec: keystrokeSamples,
            metadata: [
                "shifted": Double(after.shifted - before.shifted),
                "full": Double(after.full - before.full),
                "resyncs": Double(after.resyncs - before.resyncs),
            ]
        )
    }

    // 10. Source-mode keystroke scaling + restyle scope check
    do {
        func measureSourceKeystroke(lines: Int) -> ([TimeInterval], Int) {
            let source = tableDocument(lines: lines)
            let view = MarkdownTextView.make()
            view.mode = .source
            _ = view.setMarkdown(source)
            view.flushPendingParse()
            view.setSelectedRange(NSRange(location: 0, length: 0))
            let localParse = measureSamples(iterations: 5) {
                _ = ParsedDocument.parse(source)
            }.min() ?? 0
            let cycle = measureSamples(iterations: 7) {
                view.insertText("x", replacementRange: view.selectedRange())
            }
            view.flushPendingParse()
            let scopeLength = view.lastRestyleScope?.length ?? -1
            return (cycle.map { max(0, $0 - localParse) }, scopeLength)
        }
        let (smallSamples, _) = measureSourceKeystroke(lines: 2_500)
        let (largeSamples, scopeLen) = measureSourceKeystroke(lines: 10_000)
        let ratio = (largeSamples.min() ?? 0) / max(smallSamples.min() ?? 1e-9, 1e-9)
        results["source_mode_keystroke_tables"] = summarize(
            name: "source_mode_keystroke_tables",
            samplesSec: largeSamples,
            ratio: ratio,
            metadata: ["last_restyle_scope_length": Double(scopeLen)]
        )
    }

    // 11. Caret movement within a block
    do {
        let view = MarkdownTextView.make()
        _ = view.setMarkdown(rich10k)
        view.flushPendingParse()
        view.setSelectedRange(NSRange(location: 0, length: 0))
        let caretSamples = measureSamples(iterations: 11) {
            let current = view.selectedRange().location
            view.setSelectedRange(NSRange(location: current + 1, length: 0))
        }
        results["caret_movement_10k_lines"] = summarize(
            name: "caret_movement_10k_lines",
            samplesSec: caretSamples
        )
    }

    // 12. Focus transition on 10k lines (live preview)
    do {
        let (view, window, _) = hostedEditor()
        defer { withExtendedLifetime(window) {} }
        _ = view.setMarkdown(rich10k)
        view.flushPendingParse()
        let length = (rich10k as NSString).length
        view.setSelectedRange(NSRange(location: length / 2, length: 0))
        let focusSamples = measureSamples(iterations: 9) {
            _ = window.makeFirstResponder(view)
            _ = window.makeFirstResponder(nil)
        }
        results["focus_transition_10k_lines"] = summarize(
            name: "focus_transition_10k_lines",
            samplesSec: focusSamples
        )
    }

    // 13. Live resize tick on 10k-line table + inline math document
    do {
        let (view, window, _) = hostedEditor()
        defer { withExtendedLifetime(window) {} }
        _ = view.setMarkdown(tableAndMathDocument(lines: 10_000))
        view.flushPendingParse()
        window.contentView?.layoutSubtreeIfNeeded()
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()

        let widths: [CGFloat] = [560, 640, 520, 680, 600, 540, 660]
        var step = 0
        let resizeSamples = measureSamples(iterations: widths.count) {
            let nextWidth = widths[step % widths.count]
            step += 1
            window.setContentSize(NSSize(width: nextWidth, height: 400))
            window.contentView?.layoutSubtreeIfNeeded()
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        }
        view.viewDidEndLiveResize()
        results["live_resize_10k_tables_and_math"] = summarize(
            name: "live_resize_10k_tables_and_math",
            samplesSec: resizeSamples
        )
    }

    // 14. Scoped MarkdownStyler.apply scaling (2.5k vs 10k lines)
    do {
        func singleBlockSamples(lines: Int) -> [TimeInterval] {
            let source = largeDocument(lines: lines)
            let parsed = ParsedDocument.parse(source)
            let storage = NSTextStorage(string: source)
            let hidden = HiddenRanges(document: parsed, revealingBlock: 0)
            let midBlock = parsed.blocks[parsed.blocks.count / 2].range
            let rounds = 20
            return measureSamples(iterations: 7) {
                for _ in 0..<rounds {
                    _ = MarkdownStyler.apply(
                        document: parsed, hidden: hidden, to: storage, theme: .standard,
                        scope: midBlock)
                }
            }.map { $0 / Double(rounds) }
        }
        let smallSamples = singleBlockSamples(lines: 2_500)
        let largeSamples = singleBlockSamples(lines: 10_000)
        let ratio = (largeSamples.min() ?? 0) / max(smallSamples.min() ?? 1e-9, 1e-9)
        results["scoped_styler_scaling_4x"] = summarize(
            name: "scoped_styler_scaling_4x",
            samplesSec: largeSamples,
            ratio: ratio
        )
    }

    #if DEBUG
    let config = "Debug"
    #else
    let config = "Release"
    #endif

    return BenchReport(
        schemaVersion: 1,
        configuration: config,
        abiVersion: MarkDevCore.actualABIVersion,
        scenarios: results
    )
}

@main
@MainActor
struct MarkDevBenchMain {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        var outputPath: String?
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--output"), idx + 1 < args.count {
            outputPath = args[idx + 1]
        }

        let report = runAllScenarios()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)

        if let path = outputPath {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url)
            print("[bench] wrote Release Swift benchmark report to \(path)")
        } else if let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }
}
