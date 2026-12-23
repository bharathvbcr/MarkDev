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

/// `precondition` that also says why in Release, where Swift drops the message.
private func require(_ condition: Bool, _ message: String) {
    guard condition else { fatalError(message) }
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

/// How long each keystroke holds the main actor: the insertion, then applying
/// the finished parse.
///
/// A document past `asyncReparseByteThreshold` reparses on its own queue and is
/// restyled when that comes back, so timing `insertText` alone would miss nearly
/// all of the work. The parse itself is waited out with the clock stopped. Same
/// method as `EditorPerformanceTests.measureKeystroke`.
@MainActor
private func measureKeystrokes(
    in view: MarkdownTextView,
    iterations: Int,
    at location: Int? = nil,
    thenShow show: () -> Void = {}
) async -> [TimeInterval] {
    require(
        view.markdown.utf8.count >= MarkdownTextView.asyncReparseByteThreshold,
        "a document this small is parsed inside the insertion, on the clock")
    var samples: [TimeInterval] = []
    samples.reserveCapacity(iterations)
    for _ in 0..<iterations {
        let parses = view.parseStatistics
        let target = location.map { NSRange(location: $0, length: 0) } ?? view.selectedRange()
        var start = CFAbsoluteTimeGetCurrent()
        view.insertText("x", replacementRange: target)

        // Let the parse start, then hold the main actor until it is done, so its
        // result cannot be applied before the clock is running again. The yield
        // itself is timed: a parse quick enough to finish inside it is applied
        // there too.
        await Task.yield()
        var cost = CFAbsoluteTimeGetCurrent() - start
        let deadline = start + 60
        while view.parseStatistics == parses {
            require(CFAbsoluteTimeGetCurrent() < deadline, "the keystroke was never reparsed")
            usleep(500)
        }

        start = CFAbsoluteTimeGetCurrent()
        await view.waitForPendingParse()
        show()
        cost += CFAbsoluteTimeGetCurrent() - start
        samples.append(cost)
    }
    return samples
}

/// Counts the layout fragments TextKit asks an editor for, and passes every
/// request on to the editor.
@MainActor
private final class FragmentCounter: NSObject, @preconcurrency NSTextLayoutManagerDelegate {
    private let view: MarkdownTextView
    var made = 0

    init(counting view: MarkdownTextView) {
        self.view = view
        super.init()
        view.textLayoutManager?.delegate = self
    }

    func textLayoutManager(
        _ manager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in element: NSTextElement
    ) -> NSTextLayoutFragment {
        made += 1
        return view.textLayoutManager(manager, textLayoutFragmentFor: location, in: element)
    }
}

/// One kind of keystroke in a table-heavy document.
private enum TableEdit: String, CaseIterable {
    /// A letter at the end of a heading.
    case text
    /// A letter inside a cell of a table.
    case cell
    /// Return at the end of a row, which adds a row; then deleting it again.
    case row
    /// The first letter of a new paragraph; then deleting it again.
    case paragraph
}

/// What typing in a table-heavy document holds the main actor for, in a window.
///
/// The editor sits in a scroll view on screen, because that is what bounds the
/// work: without one its visible rect is infinite, TextKit takes the whole file
/// for the viewport, and the number describes laying out 10,000 lines that no
/// reader ever sees at once. Each keystroke is timed with the layout, display
/// and commit it causes, both for the insertion and again when the background
/// parse is applied.
///
/// Keys are `top_text`, `middle_row` and so on. Adding and removing a block are
/// measured beside typing a letter, because they renumber every block after the
/// caret, and near the top of the file that is all of them.
@MainActor
private func measureTableTyping(
    lines: Int, iterations: Int
) async -> (samples: [String: [TimeInterval]], fragments: [String: Int]) {
    let (view, window, _) = hostedEditor()
    // On screen as far as AppKit is concerned, or it would skip the display,
    // but where nobody has to look at it.
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    window.alphaValue = 0
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    _ = window.makeFirstResponder(view)
    _ = view.setMarkdown(tableDocument(lines: lines))
    await view.waitForPendingParse()

    func show() {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }
    func offset(of needle: String, from start: Int = 0) -> NSRange {
        let text = view.markdown as NSString
        let found = text.range(
            of: needle, range: NSRange(location: start, length: text.length - start))
        require(found.location != NSNotFound, "table fixture has no \(needle)")
        return found
    }

    let counter = FragmentCounter(counting: view)
    let sections = lines / 8
    var samples: [String: [TimeInterval]] = [:]
    var fragments: [String: Int] = [:]
    for (place, section) in [("top", 0), ("middle", sections / 2), ("end", sections - 1)] {
        for edit in TableEdit.allCases {
            let key = "\(place)_\(edit.rawValue)"
            let heading = offset(of: "## Section \(section)")
            let lineEnd = offset(of: "\n", from: heading.location).location
            let target: Int
            switch edit {
            case .text: target = lineEnd
            case .cell: target = offset(of: "podman is", from: lineEnd).location + 3
            case .row: target = offset(of: "| core |", from: lineEnd).location + 8
            case .paragraph: target = lineEnd + 1
            }
            // Twice: the first arrives at the edge of the drawn table and
            // reveals its source, the second lands where it was aimed.
            for _ in 0..<2 { view.setSelectedRange(NSRange(location: target, length: 0)) }
            require(view.selectedRange().location == target, "the caret missed \(key)")
            view.scrollRangeToVisible(NSRange(location: target, length: 0))
            for _ in 0..<3 {
                show()
                try? await Task.sleep(for: .milliseconds(10))
            }

            var added = NSRange(location: target, length: 0)
            for _ in 0..<iterations {
                counter.made = 0
                let parses = view.parseStatistics
                let length = view.markdown.utf16.count
                var start = CFAbsoluteTimeGetCurrent()
                switch edit {
                case .text, .cell:
                    view.insertText("x", replacementRange: view.selectedRange())
                case .row, .paragraph:
                    if added.length > 0 {
                        view.insertText("", replacementRange: added)
                    } else if edit == .row {
                        view.insertNewline(nil)
                    } else {
                        view.insertText("x", replacementRange: added)
                    }
                }
                show()
                await Task.yield()
                var cost = CFAbsoluteTimeGetCurrent() - start
                while view.parseStatistics == parses {
                    require(
                        CFAbsoluteTimeGetCurrent() < start + 60, "\(key) was never reparsed")
                    usleep(500)
                }

                start = CFAbsoluteTimeGetCurrent()
                await view.waitForPendingParse()
                show()
                cost += CFAbsoluteTimeGetCurrent() - start
                samples[key, default: []].append(cost)
                fragments[key] = max(fragments[key] ?? 0, counter.made)
                added.length = added.length > 0 ? 0 : view.markdown.utf16.count - length
            }
            if added.length > 0, edit == .row || edit == .paragraph {
                view.insertText("", replacementRange: added)
                await view.waitForPendingParse()
            }

            // Guards the point of this scenario: a viewport, not the document.
            if let manager = view.textLayoutManager,
                let viewport = manager.textViewportLayoutController.viewportRange
            {
                let shown = manager.offset(from: viewport.location, to: viewport.endLocation)
                require(
                    shown < view.markdown.utf16.count / 10,
                    "TextKit took \(shown) characters for the viewport")
            }
        }
    }
    return (samples, fragments)
}

/// How long a document takes to open from a cold highlighter: setting the text,
/// its parse, and the styling that follows.
@MainActor
private func measureOpenings(
    of source: String, attempts: Int, frame: NSRect? = nil
) async -> [TimeInterval] {
    var samples: [TimeInterval] = []
    for _ in 0..<attempts {
        SyntaxHighlighter.shared.removeAllCachedSpans()
        let start = CFAbsoluteTimeGetCurrent()
        let view = MarkdownTextView.make()
        if let frame { view.frame = frame }
        _ = view.setMarkdown(source)
        await view.waitForPendingParse()
        samples.append(CFAbsoluteTimeGetCurrent() - start)
    }
    return samples
}

/// Parses are awaited here, never flushed: `flushPendingParse()` cancels a parse
/// that may not have started, and that one still runs at the next suspension and
/// puts the old text back in the parser under the keystrokes being timed.
@MainActor
private func runAllScenarios() async -> BenchReport {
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
        await view.waitForPendingParse()
        view.setSelectedRange(NSRange(location: 0, length: 0))

        let cycleSamples = await measureKeystrokes(in: view, iterations: 9, at: 0)
        results["keystroke_10k_lines"] = summarize(
            name: "keystroke_10k_lines",
            samplesSec: cycleSamples
        )
    }

    // 5. Cold first keystroke on 10k lines
    do {
        var firstSamples: [TimeInterval] = []
        for _ in 0..<5 {
            let view = MarkdownTextView.make()
            _ = view.setMarkdown(rich10k)
            await view.waitForPendingParse()
            view.setSelectedRange(NSRange(location: 0, length: 0))
            firstSamples += await measureKeystrokes(in: view, iterations: 1, at: 0)
        }
        results["first_keystroke_10k_lines"] = summarize(
            name: "first_keystroke_10k_lines",
            samplesSec: firstSamples
        )
    }

    // 6. Opening table-heavy document (2.5k vs 10k)
    do {
        let small = tableDocument(lines: 2_500)
        let large = tableDocument(lines: 10_000)
        _ = MarkdownTextView.make().setMarkdown(tableDocument(lines: 100))

        let frame = NSRect(x: 0, y: 0, width: 700, height: 900)
        let smallSamples = await measureOpenings(of: small, attempts: 3, frame: frame)
        let largeSamples = await measureOpenings(of: large, attempts: 3, frame: frame)
        let ratio = (largeSamples.min() ?? 0) / max(smallSamples.min() ?? 1e-9, 1e-9)
        results["open_table_heavy_10k_lines"] = summarize(
            name: "open_table_heavy_10k_lines",
            samplesSec: largeSamples,
            ratio: ratio
        )
    }

    // 7. Typing in a table-heavy document, in a window (2.5k vs 10k)
    //
    // The samples are those of the slowest place and edit, so the budget holds
    // for every one of them; the metadata has the fastest sample, the median and
    // the most fragments built for each.
    do {
        let small = await measureTableTyping(lines: 2_500, iterations: 8)
        let large = await measureTableTyping(lines: 10_000, iterations: 8)
        var metadata: [String: Double] = [:]
        for (key, samples) in large.samples {
            let summary = summarize(name: key, samplesSec: samples)
            metadata["\(key)_min_ms"] = summary.minMs
            metadata["\(key)_median_ms"] = summary.medianMs
            metadata["\(key)_2500_min_ms"] = (small.samples[key]?.min() ?? 0) * 1000
            metadata["\(key)_fragments"] = Double(large.fragments[key] ?? 0)
        }
        let slowest = large.samples.max { ($0.value.min() ?? 0) < ($1.value.min() ?? 0) }
        guard let slowest, let smallSamples = small.samples[slowest.key] else {
            fatalError("no table keystrokes were measured")
        }
        let ratio = (slowest.value.min() ?? 0) / max(smallSamples.min() ?? 1e-9, 1e-9)
        results["keystroke_table_heavy_10k_lines"] = summarize(
            name: "keystroke_table_heavy_10k_lines",
            samplesSec: slowest.value,
            ratio: ratio,
            metadata: metadata
        )
    }

    // 8. Opening rich 10k-line document (2.5k vs 10k)
    do {
        let small = largeDocument(lines: 2_500)
        _ = MarkdownTextView.make().setMarkdown(largeDocument(lines: 100))

        let smallSamples = await measureOpenings(of: small, attempts: 3)
        let largeSamples = await measureOpenings(of: rich10k, attempts: 3)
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
        await view.waitForPendingParse()
        let text = view.markdown as NSString
        let anchor = text.range(of: "numbered 300 ")
        require(anchor.location != NSNotFound, "prose fixture missing anchor")
        view.setSelectedRange(NSRange(location: anchor.location + 5, length: 0))

        let before = view.parseStatistics
        let keystrokeSamples = await measureKeystrokes(in: view, iterations: 9)
        let after = view.parseStatistics
        require(after.resyncs == before.resyncs, "Rust/Swift text copies drifted")
        require(after.shifted > before.shifted, "plain prose keystroke did not shift")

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
        func measureSourceKeystroke(lines: Int) async -> ([TimeInterval], Int) {
            let source = tableDocument(lines: lines)
            let view = MarkdownTextView.make()
            view.mode = .source
            _ = view.setMarkdown(source)
            await view.waitForPendingParse()
            view.setSelectedRange(NSRange(location: 0, length: 0))
            let cycle = await measureKeystrokes(in: view, iterations: 7, at: 0)
            let scopeLength = view.lastRestyleScope?.length ?? -1
            return (cycle, scopeLength)
        }
        let (smallSamples, _) = await measureSourceKeystroke(lines: 2_500)
        let (largeSamples, scopeLen) = await measureSourceKeystroke(lines: 10_000)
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
        await view.waitForPendingParse()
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
        await view.waitForPendingParse()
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
        await view.waitForPendingParse()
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
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        var outputPath: String?
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--output"), idx + 1 < args.count {
            outputPath = args[idx + 1]
        }

        let report = await runAllScenarios()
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
