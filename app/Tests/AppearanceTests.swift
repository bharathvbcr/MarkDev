//
//  AppearanceTests.swift
//  MarkDevKitTests
//
//  What a light↔dark flip is allowed to leave behind.
//
//  Every fragment-drawn colour and every rendered bitmap must answer to the
//  view's *effective* appearance — never to the ambient `NSAppearance.current`
//  (which during layout passes is whatever AppKit last set, at launch often
//  nothing), and never to the appearance the fragment was built under. The
//  invariants here were written after measuring which of those held: palettes
//  already flipped correctly; formula ink did neither.
//

import AppKit
import CoreText
import XCTest

@testable import MarkDevKit

@MainActor
final class AppearanceTests: XCTestCase {

    // MARK: - Harness

    private func makeView(
        _ markdown: String, appearance: NSAppearance.Name? = nil
    ) -> MarkdownTextView {
        let view = MarkdownTextView.make()
        if let appearance {
            // Loudly, not by silent skip: assigning a failed lookup would
            // leave the view on whatever the ambient snapshot resolved to.
            guard let resolved = NSAppearance(named: appearance) else {
                XCTFail("no such appearance: \(appearance.rawValue)")
                return view
            }
            view.appearance = resolved
        }
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 900)
        view.setMarkdown(markdown)
        // Live preview reveals the block holding the caret, so park it clear
        // of anything this test inspects.
        view.setSelectedRange(NSRange(location: 0, length: 0))
        layout(view)
        return view
    }

    private func layout(_ view: MarkdownTextView) {
        guard let manager = view.textLayoutManager else { return }
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        manager.invalidateLayout(for: manager.documentRange)
        manager.ensureLayout(for: manager.documentRange)
    }

    private func allFragments(_ view: MarkdownTextView) -> [MarkdownLayoutFragment] {
        guard let manager = view.textLayoutManager,
            let start = manager.documentRange.location as NSTextLocation?
        else { return [] }
        var found: [MarkdownLayoutFragment] = []
        manager.enumerateTextLayoutFragments(
            from: start, options: [.ensuresLayout]
        ) { fragment in
            if let f = fragment as? MarkdownLayoutFragment { found.append(f) }
            return true
        }
        return found
    }

    /// Mean luminance of opaque pixels — what the ink reads as.
    private func inkLuminance(_ image: CGImage) -> Double {
        guard let data = image.dataProvider?.data,
            let bytes = CFDataGetBytePtr(data), image.bitsPerPixel >= 32
        else { return -1 }
        let bpr = image.bytesPerRow, bpp = image.bitsPerPixel / 8
        var total = 0.0, count = 0.0
        for y in stride(from: 0, to: image.height, by: 2) {
            for x in stride(from: 0, to: image.width, by: 2) {
                let offset = y * bpr + x * bpp
                let alpha = Double(bytes[offset + 3]) / 255
                guard alpha > 0.5 else { continue }
                // Premultiplied: un-apply before averaging.
                let r = Double(bytes[offset]) / 255 / alpha
                let g = Double(bytes[offset + 1]) / 255 / alpha
                let b = Double(bytes[offset + 2]) / 255 / alpha
                total += (r + g + b) / 3
                count += 1
            }
        }
        return count == 0 ? -1 : total / count
    }

    /// Fraction of sampled pixels darker than 8% luminance — black ink on a
    /// dark page.
    private func fractionOfDarkPixels(_ rep: NSBitmapImageRep) -> Double {
        var dark = 0, total = 0
        for y in stride(from: 0, to: rep.pixelsHigh, by: 3) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                    continue
                }
                let lum = (c.redComponent + c.greenComponent + c.blueComponent) / 3
                total += 1
                if lum < 0.08 { dark += 1 }
            }
        }
        return total == 0 ? -1 : Double(dark) / Double(total)
    }

    /// Paints a page colour into a capture first, because the text view draws
    /// no background of its own and an unfilled bitmap is transparent black.
    private func fill(_ rep: NSBitmapImageRep, _ colour: NSColor) {
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        colour.setFill()
        NSBezierPath(rect: NSRect(
            x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func formulaInk(_ view: MarkdownTextView) -> Double? {
        for f in allFragments(view) where f.renderedContent?.cgImage != nil {
            return inkLuminance(f.renderedContent!.cgImage!)
        }
        return nil
    }

    private func secondaryOf(_ palette: BlockDecorationPalette) -> (rgb: [CGFloat], alpha: CGFloat) {
        let components = palette.secondaryColor.converted(
            to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)?
            .components ?? []
        return (Array(components.prefix(3)), components.count > 3 ? components[3] : 1)
    }

    /// Whether `secondary` is the light-appearance value (near-black).
    private func isLightInk(_ palette: BlockDecorationPalette) -> Bool {
        let s = secondaryOf(palette)
        return (s.rgb.max() ?? 1) < 0.5
    }

    // MARK: - Ink follows the view, not the ambient appearance

    /// A dark view laid out while the ambient appearance is pinned Aqua must
    /// still typeset light ink.
    ///
    /// This failed: the renderer resolved the theme's dynamic label colour
    /// against `NSAppearance.current` — during a layout pass that is whatever
    /// AppKit last set, and before any window has drawn it is the runner's own
    /// default. The bitmap was baked with ink from the wrong side, and the
    /// cache key recorded the same wrong value, so nothing ever corrected it.
    func testFormulaInkFollowsTheViewNotTheAmbientAppearance() throws {
        let ambient = try XCTUnwrap(NSAppearance(named: .aqua))
        var measuredInk: Double?
        ambient.performAsCurrentDrawingAppearance {
            let view = makeView("$$2 + 2$$\n", appearance: .darkAqua)
            view.mode = .reading
            layout(view)
            measuredInk = formulaInk(view)
        }

        let ink = try XCTUnwrap(
            measuredInk, "the formula resolved to a bitmap")
        XCTAssertGreaterThan(
            ink, 0.6,
            "a formula in a dark view must be typeset in light ink; got \(ink)")
    }

    /// The mirror case: a light view with the ambient pinned dark.
    func testFormulaInkStaysDarkWhenTheViewIsLight() throws {
        let ambient = try XCTUnwrap(NSAppearance(named: .darkAqua))
        var measuredInk: Double?
        ambient.performAsCurrentDrawingAppearance {
            let view = makeView("$$2 + 2$$\n", appearance: .aqua)
            view.mode = .reading
            layout(view)
            measuredInk = formulaInk(view)
        }

        let ink = try XCTUnwrap(measuredInk)
        XCTAssertLessThan(
            ink, 0.4,
            "a formula in a light view must be typeset in dark ink; got \(ink)")
    }

    // MARK: - Bitmaps survive an appearance flip only by being replaced

    /// Flipping the view's appearance must re-resolve rendered content on the
    /// fragments already holding bitmaps — TextKit reuses the same fragment
    /// objects across an appearance change, so nothing else will ask again.
    func testFormulaReResolvesWhenTheAppearanceFlips() throws {
        let view = makeView("$$x + y$$\n", appearance: .aqua)
        view.mode = .reading
        layout(view)

        let before = try XCTUnwrap(formulaInk(view), "light pass produced a bitmap")
        XCTAssertLessThan(before, 0.4)

        view.appearance = NSAppearance(named: .darkAqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        layout(view)

        let after = try XCTUnwrap(formulaInk(view), "dark pass produced a bitmap")
        XCTAssertGreaterThan(
            after, 0.6,
            "after flipping to dark the formula must be re-rendered in light "
                + "ink; still \(after)")
    }

    // MARK: - Palettes

    /// After a flip, every fragment — including ones far below the fold — must
    /// read colours through the same snapshot the view just captured.
    ///
    /// Pins the distribution mechanism itself: today the hand-out walk happens
    /// to reach everything, and this test is where a macOS change that breaks
    /// that would be noticed first.
    func testEveryFragmentReadsTheCurrentPaletteAfterAFlip() {
        let body = (1...120).map { "Paragraph \($0) of prose." }.joined(separator: "\n\n")
        let view = makeView("- one\n- two\n" + body, appearance: .aqua)

        view.appearance = NSAppearance(named: .darkAqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let fragments = allFragments(view)
        XCTAssertGreaterThan(fragments.count, 50, "harness: the document is tall")
        for fragment in fragments {
            XCTAssertFalse(
                isLightInk(fragment.requirePalette()),
                "a fragment below the fold kept the light palette")
        }

        view.appearance = NSAppearance(named: .aqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        for fragment in allFragments(view) {
            XCTAssertTrue(isLightInk(fragment.requirePalette()), "flipping back missed one")
        }
    }

    /// A theme change must reach fragments already laid out.
    ///
    /// Marker fonts are captured per palette (`listMarkerFont` is sized from
    /// `bodyFont`), and TextKit reuses fragments across a restyle, so a bigger
    /// body font used to leave bullets drawn at the old size until each
    /// fragment happened to be rebuilt.
    func testThemeChangeReachesExistingFragments() throws {
        let view = makeView("- one\n- two\n", appearance: .aqua)
        let before = try XCTUnwrap(allFragments(view).first)?
            .requirePalette().listMarkerFont

        var bigger = EditorTheme.standard
        bigger.bodyFont = .systemFont(ofSize: EditorTheme.standard.bodyFont.pointSize * 2)
        view.theme = bigger
        layout(view)

        let after = try XCTUnwrap(allFragments(view).first)?.requirePalette().listMarkerFont
        XCTAssertNotEqual(
            CTFontGetSize(before!), CTFontGetSize(after!),
            "an existing fragment kept the previous theme's marker font")
    }

    // MARK: - The reader's symptom, end to end

    /// A real window flips; what lands in the bitmap must contain no black
    /// ink on a dark page.
    ///
    /// This is the reported symptom stated as pixels — bullets, numbers,
    /// labels, rules, chips and panels drawn from a stale light palette are
    /// exactly "black text in dark mode". The document deliberately holds one
    /// of every drawn decoration, and no rendered bitmap (those carry their
    /// own ink and are covered by the formula tests above).
    func testInWindowFlipLeavesNoBlackInkOnADarkPage() throws {
        let doc = """
            - alpha item
            - beta item

            3. third numbered
            4. fourth numbered

            > a quote worth quoting

            ---

            ```swift
            let x = 1
            ```

            | first | second |
            |-------|--------|
            | a     | b      |

            - [ ] an open task
            - [x] a done task

            [!NOTE]
            Something the reader should know.
            """
        let view = makeView(doc)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 900),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.appearance = NSAppearance(named: .aqua)
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        layout(view)

        window.appearance = NSAppearance(named: .darkAqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(
            view.effectiveAppearance.name, .darkAqua, "harness: must inherit")
        layout(view)

        let capture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        fill(capture, NSColor(calibratedWhite: 0.12, alpha: 1))
        view.cacheDisplay(in: view.bounds, to: capture)

        let blackInk = fractionOfDarkPixels(capture)
        XCTAssertLessThan(
            blackInk, 0.005,
            "black ink survived the flip to dark — some surface is still drawn "
                + "in the light palette (\(String(format: "%.2f%%", blackInk * 100)))")
    }

    // MARK: - Stress

    private static let richDocument = """
        # Appearances

        - bullets survive anything
          - nested deeper
        7. seventh
        8. eighth

        > quoted once

        $$e^{i\\pi} + 1 = 0$$

        ```sh
        echo hello
        ```

        | h1 | h2 |
        |----|----|
        | a  | b  |

        - [ ] open
        - [x] closed

        ---

        [!TIP]
        A callout.
        """

    /// Every fragment reads the store's palette, and any fragment holding a
    /// bitmap was resolved against the generation now current.
    private func assertEverythingCurrent(
        _ view: MarkdownTextView, _ stage: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let store = view.paletteStore
        for fragment in allFragments(view) {
            if fragment.paletteStore !== store {
                XCTFail("\(stage): a fragment carries another view's store",
                    file: file, line: line)
                return
            }
            if fragment.renderedContent != nil || fragment.renderFailure != nil {
                XCTAssertEqual(
                    fragment.stampedGeneration, store.generation,
                    "\(stage): a bitmap outlived the appearance it was made for",
                    file: file, line: line)
            }
        }
    }

    private func assertInkMatchesAppearance(
        _ view: MarkdownTextView, _ stage: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        guard let ink = formulaInk(view) else { return }
        let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        if dark {
            XCTAssertGreaterThan(ink, 0.6, "\(stage): dark page, dark formula ink",
                file: file, line: line)
        } else {
            XCTAssertLessThan(ink, 0.4, "\(stage): light page, light formula ink",
                file: file, line: line)
        }
    }

    /// A seeded storm: flips interleaved with edits, mode changes and scrolls.
    ///
    /// The point is the interleaving — a flip that lands between an edit and
    /// its reparse, or while the caret sits inside a formula's source — which
    /// is where a hand-out walk would have missed something.
    func testFlipStormAcrossEditsModesAndScrolls() throws {
        try runFlipStorm(seed: 0x9E3779B97F4A7C15, rounds: 24)
    }

    /// The same storm across more seeds: each seed is a different interleaving
    /// of flips against reparses, reveals and layout passes.
    func testFlipStormSurvivesManySeeds() throws {
        for seed in UInt64(1)...8 {
            try runFlipStorm(seed: seed &* 0x9E37_79B9_7F4A_7C15, rounds: 14)
        }
    }

    private func runFlipStorm(seed: UInt64, rounds: Int) throws {
        let view = makeView(Self.richDocument, appearance: .aqua)

        // The storm scrolls to a random offset, so it divides by the
        // document's length. An empty document therefore makes this a
        // `% 0` — a *trap*, not a failure, which takes the whole runner
        // down; XCTest then resumes at the next test and reports the short
        // run as a passing one, exactly as this repository's notes warn.
        //
        // And an empty document here is not hypothetical: it is what a bug in
        // the FFI bridge produces, so the harness would crash hardest at the
        // moment it had the most to say. Assert the fixture loaded, once, and
        // this stays a failure with a name on it.
        XCTAssertFalse(
            view.markdown.isEmpty,
            "the fixture did not load — the editor refused it, and every "
                + "assertion below would be about an empty document")
        guard !view.markdown.isEmpty else { return }

        var seed = seed
        func next(_ modulus: UInt64) -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            // Belt and braces: no arithmetic in a stress harness may trap.
            guard modulus > 0 else { return 0 }
            return (seed >> 33) % modulus
        }

        let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]
        let modes: [EditorMode] = [.livePreview, .reading, .source]

        for round in 0..<rounds {
            switch next(3) {
            case 0:
                view.appearance = NSAppearance(named: appearances[Int(next(2))])
            case 1:
                view.mode = modes[Int(next(UInt64(modes.count)))]
            default:
                // Typing at the parked caret: an ordinary keystroke, which
                // reparses, restyles, and must not disturb what a flip fixed.
                // Only where it can commit — reading mode is read-only by
                // design, and a silent no-op here would make this round's
                // "edit" vacuous rather than adversarial.
                if view.isEditable {
                    view.insertText("x", replacementRange: view.selectedRange())
                }
            }
            // Scroll sometimes: TextKit lays out new regions, whose fragments
            // were created under whatever generation was current.
            if next(2) == 0, let storage = view.textStorage {
                view.scrollRangeToVisible(
                    NSRange(location: Int(next(UInt64(storage.length))), length: 1))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            layout(view)
            assertEverythingCurrent(view, "round \(round)")
            try assertInkMatchesAppearance(view, "round \(round)")

            // And end every even round back on the starting side, so the test
            // also proves the flip path is traversable in both directions
            // repeatedly rather than only away from where it started.
            if round % 2 == 1 {
                view.appearance = NSAppearance(named: .aqua)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                layout(view)
                try assertInkMatchesAppearance(view, "round \(round) reset")
            }
        }
    }

    /// A flip landing between an edit and its catch-up reparse.
    ///
    /// Typing schedules its reparse for the next runloop turn; the appearance
    /// hook can fire inside that window, when `parsed` still describes the
    /// pre-keystroke document. Nothing here may style from that parse or
    /// corrupt what the catch-up finds.
    ///
    /// Live preview, deliberately: reading mode is read-only by design, and
    /// typing into it is a silent no-op — the harness must not mistake that
    /// for an edit the flip destroyed.
    func testFlipDuringPendingEditKeepsEverythingConsistent() throws {
        let view = makeView("- one\n\n$$x + y$$\n", appearance: .aqua)
        layout(view)

        let length = try XCTUnwrap(view.textStorage?.length)
        view.insertText("typed ", replacementRange: view.selectedRange())
        XCTAssertEqual(
            view.textStorage?.length, length + "typed ".count,
            "harness: the keystroke must have committed before the flip")
        // No pump: the keystroke's catch-up has not run. Flip inside that gap.
        view.appearance = NSAppearance(named: .darkAqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        layout(view)

        XCTAssertEqual(
            view.textStorage?.length, length + "typed ".count,
            "the edit survived the flip")
        XCTAssertTrue(
            view.markdown.contains("typed "),
            "the document still holds what was typed")
        assertEverythingCurrent(view, "flip during pending edit")
        try assertInkMatchesAppearance(view, "flip during pending edit")
    }

    /// The caret sits *inside* a formula's source when the system flips.
    ///
    /// The block is revealed — its source is on screen and no bitmap exists —
    /// so there is nothing to re-resolve, and nothing may crash trying. When
    /// the reader leaves, the block must render in whatever generation is
    /// current by then.
    func testFlipWhileCaretIsInsideFormulaSource() throws {
        let view = makeView("before\n\n$$x + y$$\n", appearance: .aqua)
        let dollar = try XCTUnwrap((view.textStorage?.string as NSString?)?
            .range(of: "$$"))
        view.setSelectedRange(NSRange(location: dollar.location + 1, length: 0))
        layout(view)
        XCTAssertNil(
            formulaInk(view),
            "harness: the caret should have revealed the formula's source")

        view.appearance = NSAppearance(named: .darkAqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        layout(view)
        assertEverythingCurrent(view, "caret inside revealed formula")

        // Leaving the block collapses it again, and the bitmap that appears
        // belongs to the appearance flipped to, not the one it was typed in.
        view.setSelectedRange(NSRange(location: 0, length: 0))
        layout(view)
        let ink = try XCTUnwrap(formulaInk(view), "leaving the block renders it")
        XCTAssertGreaterThan(ink, 0.6, "dark page needs light ink")
    }

    /// A table row is revealed (grid absent) across a flip, then collapsed.
    func testFlipWithRevealedTableRow() {
        let view = makeView("| a | b |\n|---|---|\n| 1 | 2 |\n", appearance: .aqua)
        view.setSelectedRange(NSRange(location: 4, length: 0))
        layout(view)

        view.appearance = NSAppearance(named: .darkAqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        layout(view)
        assertEverythingCurrent(view, "revealed table")

        view.setSelectedRange(NSRange(location: 0, length: 0))
        layout(view)
        let rows = allFragments(view).filter { fragment in
            if case .tableRow = fragment.decoration { return true }
            return false
        }
        XCTAssertFalse(rows.isEmpty, "collapsing again restores the grid")
    }

    /// Two flips inside one runloop turn: the store advances two generations,
    /// and anything resolved lazily must land on the *final* one.
    func testDoubleFlipWithinOneRunloopTurn() throws {
        let view = makeView("$$x$$\n", appearance: .aqua)
        view.mode = .reading
        layout(view)

        view.appearance = NSAppearance(named: .darkAqua)
        view.appearance = NSAppearance(named: .aqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        layout(view)

        assertEverythingCurrent(view, "double flip")
        let ink = try XCTUnwrap(formulaInk(view))
        XCTAssertLessThan(ink, 0.4, "back on aqua, ink must be dark again")
    }

    /// Many views flipping independently — split panes, the peek panel, a
    /// preview: each has its own store, and none may leak into another.
    func testIndependentViewsFlipIndependently() throws {
        let light = makeView(Self.richDocument, appearance: .aqua)
        let dark = makeView(Self.richDocument, appearance: .darkAqua)

        for _ in 0..<6 {
            light.appearance = NSAppearance(named: .darkAqua)
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try assertInkMatchesAppearance(dark, "dark pane during light's flip")
            light.appearance = NSAppearance(named: .aqua)
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try assertInkMatchesAppearance(light, "light pane after flip back")
        }
        try assertInkMatchesAppearance(dark, "dark pane untouched")
    }

    // MARK: - The zoom viewer under an open window

    /// A picture opened large re-renders when the system flips beneath it.
    ///
    /// The viewer's background is `textBackgroundColor`, which follows the
    /// appearance; its bitmap does not follow anything by itself. Without the
    /// re-render, a formula opened in light mode is black ink on a dark
    /// window after the flip — the reader's report, one surface over.
    func testZoomViewerRerendersWhenTheSystemFlipsUnderneath() throws {
        // The runner's own appearance is dark, so flipping the app *to dark*
        // would be no change and fire nothing. Start from light explicitly,
        // and put it back — NSApp appearance outlives this test otherwise.
        let originalAppAppearance = NSApp?.appearance
        defer { NSApp?.appearance = originalAppAppearance }
        NSApp?.appearance = NSAppearance(named: .aqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let viewer = ContentZoomViewer()
        defer { viewer.dismiss() }
        var appearance = SemanticPalette.Appearance.light
        XCTAssertTrue(
            viewer.present(
                RenderedBlock(kind: .math, source: "x + y"),
                documentDirectory: nil
            ) { (appearance.isDark ? NSColor.white : NSColor.black, appearance) },
            "the formula rendered at viewing size")
        XCTAssertTrue(viewer.isPresented, "harness: the window opened")
        let before = try XCTUnwrap(viewer.shownImageForTesting)

        appearance = .dark
        NSApp?.appearance = NSAppearance(named: .darkAqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(
            viewer.effectiveAppearanceForTesting?.name, .darkAqua,
            "harness: the window followed the app")
        let afterDark = try XCTUnwrap(viewer.shownImageForTesting)
        XCTAssertFalse(
            afterDark === before,
            "the bitmap must have been rendered again for the new appearance")

        appearance = .light
        NSApp?.appearance = NSAppearance(named: .aqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let afterLight = try XCTUnwrap(viewer.shownImageForTesting)
        XCTAssertFalse(afterLight === afterDark, "and again on flipping back")
    }

    private func zoomBitmapSignature(_ image: NSImage?) throws -> Data {
        let image = try XCTUnwrap(image)
        var rect = CGRect(origin: .zero, size: image.size)
        let cgImage = try XCTUnwrap(
            image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        return try XCTUnwrap(NSBitmapImageRep(cgImage: cgImage).tiffRepresentation)
    }

    /// Zoomed Mermaid diagrams and embedded notes must honor Increase Contrast
    /// on initial render and re-render in place when Increase Contrast toggles.
    func testZoomViewerPreservesHighContrastForMermaidAndNoteEmbeds() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("markdev-zoom-hc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "# Embedded Heading\n\nBody text for high-contrast zoom verification.\n"
            .write(
                to: directory.appendingPathComponent("EmbeddedNote.md"),
                atomically: true,
                encoding: .utf8)

        let diagramBlock = RenderedBlock(
            kind: .diagram,
            source: "flowchart LR\n  A[Start] --> B[End]")
        let noteBlock = RenderedBlock(
            kind: .noteEmbed(title: "Embedded Note"),
            source: "EmbeddedNote")

        var diagramSignatures: [SemanticPalette.Appearance: Data] = [:]
        var noteSignatures: [SemanticPalette.Appearance: Data] = [:]

        try SemanticPalette.Appearance.forEach { mode in
            let ink = SemanticPalette.Tokens.text.color(for: mode)
            let diagram = try ZoomedContent.render(
                diagramBlock,
                documentDirectory: directory,
                textColor: ink,
                appearance: mode
            ).get()
            diagramSignatures[mode] = try zoomBitmapSignature(diagram.image)

            let note = try ZoomedContent.render(
                noteBlock,
                documentDirectory: directory,
                textColor: ink,
                appearance: mode
            ).get()
            noteSignatures[mode] = try zoomBitmapSignature(note.image)
        }

        XCTAssertNotEqual(
            diagramSignatures[.light], diagramSignatures[.highContrastLight],
            "zoomed light Mermaid diagram must differ under Increase Contrast")
        XCTAssertNotEqual(
            diagramSignatures[.dark], diagramSignatures[.highContrastDark],
            "zoomed dark Mermaid diagram must differ under Increase Contrast")
        XCTAssertNotEqual(
            noteSignatures[.light], noteSignatures[.highContrastLight],
            "zoomed light note embed must differ under Increase Contrast")
        XCTAssertNotEqual(
            noteSignatures[.dark], noteSignatures[.highContrastDark],
            "zoomed dark note embed must differ under Increase Contrast")

        // Verify live Increase Contrast toggles re-render an open zoom viewer
        // in place while keeping VoiceOver metadata intact.
        let pairs: [(SemanticPalette.Appearance, SemanticPalette.Appearance)] = [
            (.light, .highContrastLight),
            (.dark, .highContrastDark),
        ]
        for block in [diagramBlock, noteBlock] {
            for (standard, highContrast) in pairs {
                let viewer = ContentZoomViewer()
                defer { viewer.dismiss() }
                let baseAppearance = try XCTUnwrap(NSAppearance(named: standard.baseName))

                standard.withContrast {
                    XCTAssertTrue(
                        viewer.present(block, documentDirectory: directory) {
                            let mode = SemanticPalette.Appearance(nsAppearance: baseAppearance)
                            return (SemanticPalette.Tokens.text.color(for: mode), mode)
                        },
                        "\(standard): viewer must present \(block.kind)")
                }
                let beforeImage = try XCTUnwrap(viewer.shownImageForTesting)
                let beforeSig = try zoomBitmapSignature(beforeImage)
                let expectedLabel = viewer.imageViewForTesting.accessibilityLabel()

                highContrast.withContrast {
                    viewer.scrollViewForTesting?.viewDidChangeEffectiveAppearance()
                }
                let afterImage = try XCTUnwrap(viewer.shownImageForTesting)
                let afterSig = try zoomBitmapSignature(afterImage)
                XCTAssertFalse(
                    afterImage === beforeImage,
                    "\(highContrast): live Increase Contrast toggle must swap bitmap")
                XCTAssertNotEqual(
                    afterSig, beforeSig,
                    "\(highContrast): re-rendered bitmap pixels must reflect Increase Contrast")
                XCTAssertEqual(
                    viewer.imageViewForTesting.accessibilityLabel(),
                    expectedLabel,
                    "\(highContrast): VoiceOver label must survive live appearance swap")

                standard.withContrast {
                    viewer.scrollViewForTesting?.viewDidChangeEffectiveAppearance()
                }
                let restoredSig = try zoomBitmapSignature(viewer.shownImageForTesting)
                XCTAssertEqual(
                    restoredSig, beforeSig,
                    "\(standard): toggling Increase Contrast off must restore standard bitmap")
            }
        }
    }

    // MARK: - Contrast floors

    private struct RGBA {
        var r = 0.0, g = 0.0, b = 0.0, a = 1.0
        init(_ colour: CGColor) {
            if let c = colour.converted(
                to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)?
                .components
            {
                r = Double(c[0]); g = Double(c[1]); b = Double(c[2])
                a = c.count > 3 ? Double(c[3]) : 1
            }
        }
        /// Composited over `backdrop` (also RGBA), channel-wise.
        func over(_ backdrop: RGBA) -> RGBA {
            RGBA(
                r: a * r + (1 - a) * backdrop.r,
                g: a * g + (1 - a) * backdrop.g,
                b: a * b + (1 - a) * backdrop.b, a: 1)
        }
        var luminanceIsDark: Bool { (r + g + b) / 3 < 0.5 }
        /// What `CGColor.copy(alpha:)` does at the draw sites — replaces, not
        /// multiplies — stated once here so the pins measure what ships.
        func copyAlpha(_ alpha: Double) -> RGBA {
            RGBA(r: r, g: g, b: b, a: alpha)
        }
        private init(r: Double, g: Double, b: Double, a: Double) {
            self.r = r; self.g = g; self.b = b; self.a = a
        }
    }

    /// WCAG relative luminance (WCAG 2.2 sRGB linearization threshold 0.04045).
    private func luminance(_ c: RGBA) -> Double {
        func linear(_ v: Double) -> Double {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    private func contrastRatio(_ front: RGBA, _ back: RGBA) -> Double {
        let l1 = luminance(front), l2 = luminance(back)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func page(for mode: SemanticPalette.Appearance) -> RGBA {
        RGBA(SemanticPalette.Tokens.page.color(for: mode).cgColor)
    }

    /// Resolves a dynamic `NSColor` against a specific `NSAppearance` without
    /// relying on ambient process appearance.
    private func resolveColor(_ color: NSColor, in mode: SemanticPalette.Appearance) throws -> RGBA {
        let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
        var resolved = color.cgColor
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.cgColor
        }
        return RGBA(resolved)
    }

    /// The language label must read on its own code panel in all four
    /// appearances — WCAG's non-text floor of 3:1.
    func testCodeLabelReadsOnItsOwnPanel() throws {
        try SemanticPalette.Appearance.forEach { mode in
            let background = page(for: mode)
            let view = makeView("```sh\nx\n```\n", appearance: mode.baseName)
            // Effective-appearance propagation for a windowless view lands
            // on a later runloop pass; every reader of the store pumps first.
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let palette = view.paletteStore.current

            let panel = RGBA(palette.codeBackground).over(background)
            let label = RGBA(palette.secondaryColor).over(panel)
            let ratio = contrastRatio(label, panel)
            XCTAssertGreaterThan(
                ratio, 3.0,
                "\(mode): the language label reads at "
                    + "\(String(format: "%.2f", ratio)):1 on its own code panel")

            // And it adapts: dimmed decoration ink must sit on the page's own
            // side of grey — lighter than a dark page, darker than a light one.
            let strokeOverPage = RGBA(palette.checkboxUncheckedBorder).over(background)
            XCTAssertEqual(
                strokeOverPage.luminanceIsDark, !mode.isDark,
                "\(mode): decoration ink resolved on the wrong side")
        }
    }

    /// An unticked checkbox must keep an edge against the page across all four
    /// appearances.
    func testUntickedCheckboxKeepsAnEdge() throws {
        SemanticPalette.Appearance.forEach { mode in
            let background = page(for: mode)
            let view = makeView("- [ ] open\n", appearance: mode.baseName)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let stroke = RGBA(view.paletteStore.current.checkboxUncheckedBorder).over(background)
            let ratio = contrastRatio(stroke, background)
            XCTAssertGreaterThanOrEqual(
                ratio, 4.5,
                "\(mode): an open task's box reads at "
                    + "\(String(format: "%.2f", ratio)):1 against the page")
        }
    }

    // MARK: - Rasterized Core Text glyph contrast

    /// Captures `view` at an explicit Retina `scale` over a solid `pageColor`
    /// backdrop so Core Text glyph pixels can be sampled directly.
    private func capture(
        _ view: MarkdownTextView, pageColor: NSColor, scale: CGFloat
    ) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width * scale),
            pixelsHigh: Int(view.bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = view.bounds.size
        fill(rep, pageColor)
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func viewRect(
        _ fragmentRect: CGRect, in fragment: MarkdownLayoutFragment, view: MarkdownTextView
    ) -> CGRect {
        fragmentRect.offsetBy(
            dx: fragment.layoutFragmentFrame.minX + view.textContainerOrigin.x,
            dy: fragment.layoutFragmentFrame.minY + view.textContainerOrigin.y)
    }

    private func sampleRGBA(
        in rep: NSBitmapImageRep, at point: CGPoint, scale: CGFloat
    ) -> RGBA? {
        let px = min(max(Int(round(point.x * scale)), 0), rep.pixelsWide - 1)
        let py = min(max(Int(round(point.y * scale)), 0), rep.pixelsHigh - 1)
        guard let color = rep.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else {
            return nil
        }
        return RGBA(color.cgColor)
    }

    /// Peak WCAG 2.2 contrast ratio among all rendered pixels inside `rect`
    /// against `background`, avoiding dilution from antialiased glyph edges.
    private func peakContrast(
        in rep: NSBitmapImageRep, rect: CGRect, scale: CGFloat, against background: RGBA
    ) -> Double {
        let minX = max(0, Int(floor(rect.minX * scale)))
        let maxX = min(rep.pixelsWide - 1, Int(ceil(rect.maxX * scale)))
        let minY = max(0, Int(floor(rect.minY * scale)))
        let maxY = min(rep.pixelsHigh - 1, Int(ceil(rect.maxY * scale)))
        guard minX <= maxX, minY <= maxY else { return 0 }

        var best = 0.0
        for py in minY...maxY {
            for px in minX...maxX {
                guard let sample = rep.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else {
                    continue
                }
                let ratio = contrastRatio(RGBA(sample.cgColor), background)
                if ratio > best { best = ratio }
            }
        }
        return best
    }

    /// Every Core Text glyph drawn through `measuredLine` — ordered numbers,
    /// bullets, code block labels, `.toggleSource` control chips, and custom
    /// task status glyphs — must honour the graphics context fill colour and
    /// reach WCAG 2.2 SC 1.4.3 (>= 4.5:1) across light, dark, and high-contrast
    /// macOS appearances.
    func testMeasuredLineGlyphsMeetContrastAcrossAppearances() async throws {
        let doc = """
            Intro.

            1. ordered item

            - bullet item

            ```swift
            let x = 1
            ```

            ```mermaid
            gantt
                title A gantt
            ```

            - [/] in progress task
            """

        let lightPage = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let darkPage = NSColor(srgbRed: 0.118, green: 0.118, blue: 0.118, alpha: 1)

        let scale: CGFloat = 2
        try await SemanticPalette.Appearance.forEachAsync { mode in
            let pageColor = mode.isDark ? darkPage : lightPage
            let view = makeView(doc, appearance: mode.baseName)
            try await Task.sleep(for: .milliseconds(50))
            await view.settleRasters()
            layout(view)

            XCTAssertEqual(
                SemanticPalette.Appearance(nsAppearance: view.effectiveAppearance), mode,
                "harness: view must adopt \(mode)")

            let rep = try capture(view, pageColor: pageColor, scale: scale)
            let pageRGBA = RGBA(pageColor.cgColor)
            let fragments = allFragments(view)

            // 1. Ordered list number (`drawListMarker`)
            let ordered = try XCTUnwrap(
                fragments.first { $0.listMarker == "1." },
                "\(mode): expected ordered list marker fragment")
            let orderedGutter = try XCTUnwrap(ordered.gutterRect)
            let orderedBox = CGRect(
                x: orderedGutter.minX,
                y: orderedGutter.minY,
                width: orderedGutter.width - MarkdownLayoutFragment.Metrics.listMarkerGap,
                height: orderedGutter.height)
            let orderedContrast = peakContrast(
                in: rep,
                rect: viewRect(orderedBox, in: ordered, view: view),
                scale: scale,
                against: pageRGBA)
            XCTAssertGreaterThanOrEqual(
                orderedContrast, 4.5,
                "\(mode): ordered number contrast "
                    + "\(String(format: "%.2f", orderedContrast)):1 is below 4.5:1")

            // 2. Unordered list bullet (`drawListMarker`)
            let bullet = try XCTUnwrap(
                fragments.first { $0.listMarker != nil && $0.listMarker != "1." },
                "\(mode): expected bullet list marker fragment")
            let bulletGutter = try XCTUnwrap(bullet.gutterRect)
            let bulletBox = CGRect(
                x: bulletGutter.minX,
                y: bulletGutter.minY,
                width: bulletGutter.width - MarkdownLayoutFragment.Metrics.listMarkerGap,
                height: bulletGutter.height)
            let bulletContrast = peakContrast(
                in: rep,
                rect: viewRect(bulletBox, in: bullet, view: view),
                scale: scale,
                against: pageRGBA)
            XCTAssertGreaterThanOrEqual(
                bulletContrast, 4.5,
                "\(mode): bullet contrast "
                    + "\(String(format: "%.2f", bulletContrast)):1 is below 4.5:1")

            // 3. Code block language label (`drawBlockLabel`)
            let labelled = try XCTUnwrap(
                fragments.first { $0.blockLabel != nil },
                "\(mode): expected code block label fragment")
            let codeRect = labelled.decorationRect
            let stripHeight =
                MarkdownLayoutFragment.Metrics.labelHeight
                + MarkdownLayoutFragment.Metrics.blockPadding
            let labelBox = CGRect(
                x: codeRect.minX + MarkdownLayoutFragment.Metrics.panelInset - 1,
                y: codeRect.minY + 1,
                width: 60,
                height: stripHeight - 2)
            let panelBgPoint = CGPoint(
                x: codeRect.midX + labelled.layoutFragmentFrame.minX + view.textContainerOrigin.x,
                y: codeRect.minY + stripHeight / 2
                    + labelled.layoutFragmentFrame.minY + view.textContainerOrigin.y)
            let panelBg = try XCTUnwrap(
                sampleRGBA(in: rep, at: panelBgPoint, scale: scale),
                "\(mode): could not sample code panel background")
            let labelContrast = peakContrast(
                in: rep,
                rect: viewRect(labelBox, in: labelled, view: view),
                scale: scale,
                against: panelBg)
            XCTAssertGreaterThanOrEqual(
                labelContrast, 4.5,
                "\(mode): block label contrast "
                    + "\(String(format: "%.2f", labelContrast)):1 is below 4.5:1")

            // 4. Failed diagram `.toggleSource` control chip (`drawControls`)
            let toggleFragment = try XCTUnwrap(
                fragments.first { $0.offersSourceToggle },
                "\(mode): expected failed diagram with toggleSource chip")
            let chipRect = try XCTUnwrap(
                toggleFragment.controlRects.first { $0.control == .toggleSource }?.rect,
                "\(mode): expected toggleSource control rect")
            let chipViewRect = viewRect(chipRect, in: toggleFragment, view: view)
            let chipBg = try XCTUnwrap(
                sampleRGBA(
                    in: rep,
                    at: CGPoint(x: chipViewRect.minX + 2.5, y: chipViewRect.midY),
                    scale: scale),
                "\(mode): could not sample toggleSource chip background")
            let chipContrast = peakContrast(
                in: rep,
                rect: chipViewRect.insetBy(dx: 3, dy: 2),
                scale: scale,
                against: chipBg)
            XCTAssertGreaterThanOrEqual(
                chipContrast, 4.5,
                "\(mode): toggleSource chip contrast "
                    + "\(String(format: "%.2f", chipContrast)):1 is below 4.5:1")

            // 5. Custom task status glyph (`drawCheckbox`)
            let taskFragment = try XCTUnwrap(
                fragments.first { $0.taskStatus == "/" },
                "\(mode): expected custom task status fragment")
            let side = MarkdownLayoutFragment.Metrics.checkboxSide
            let boxRect = CGRect(
                x: MarkdownLayoutFragment.checkboxX(
                    textIndent: taskFragment.textIndent,
                    indentCarriedByFragment: taskFragment.indentCarriedByFragment,
                    gutter: MarkdownLayoutFragment.Metrics.checkboxGutter,
                    inset: MarkdownLayoutFragment.Metrics.checkboxInset),
                y: (taskFragment.layoutFragmentFrame.height - side) / 2,
                width: side,
                height: side)
            let boxViewRect = viewRect(boxRect, in: taskFragment, view: view)
            let boxBg = try XCTUnwrap(
                sampleRGBA(
                    in: rep,
                    at: CGPoint(x: boxViewRect.minX + 2.5, y: boxViewRect.minY + 2.5),
                    scale: scale),
                "\(mode): could not sample checkbox accent background")
            let taskContrast = peakContrast(
                in: rep,
                rect: boxViewRect.insetBy(dx: 2, dy: 2),
                scale: scale,
                against: boxBg)
            XCTAssertGreaterThanOrEqual(
                taskContrast, 4.5,
                "\(mode): custom task status glyph contrast "
                    + "\(String(format: "%.2f", taskContrast)):1 is below 4.5:1")
        }
    }

    /// Resolves a dynamic `NSColor` to `RGBA` under `appearance`.
    private func resolveRGBA(_ color: NSColor, under appearance: NSAppearance) -> RGBA {
        var cg = color.cgColor
        appearance.performAsCurrentDrawingAppearance {
            cg = (color.usingColorSpace(.sRGB) ?? color).cgColor
        }
        return RGBA(cg)
    }

    /// Extracts the foreground `RGBA` of the first glyph run in a `CTLine`.
    private func firstRunForegroundRGBA(_ line: CTLine) -> RGBA? {
        let runs = CTLineGetGlyphRuns(line) as NSArray
        for case let run as CTRun in runs {
            guard let attrs = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any] else {
                continue
            }
            if let nsColor = attrs[.foregroundColor] as? NSColor {
                return RGBA((nsColor.usingColorSpace(.sRGB) ?? nsColor).cgColor)
            }
            let ctKey = NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String)
            if let value = attrs[ctKey], CFGetTypeID(value as CFTypeRef) == CGColor.typeID {
                return RGBA(value as! CGColor)
            }
        }
        return nil
    }

    /// Automated 4-appearance WCAG 2.2 Level AA contrast matrix covering
    /// borders, rules, note cards, Yellow-accent checkmarks, markers,
    /// inline code/tag tokens, all syntax kinds, and all callout accents.
    func testFourAppearanceWCAGContrastMatrix() throws {
        let lightPage = RGBA(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        let darkPage = RGBA(CGColor(red: 0.118, green: 0.118, blue: 0.118, alpha: 1))

        let theme = EditorTheme.standard
        try SemanticPalette.Appearance.forEach { mode in
            let page = mode.isDark ? darkPage : lightPage
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            let label = "\(mode)"

            let codePanel = resolveRGBA(theme.codeBackground, under: appearance).over(page)
            let controlSurface = resolveRGBA(theme.controlBackground, under: appearance).over(page)
            let noteSurface = resolveRGBA(theme.noteCardBackground, under: appearance).over(page)

            // Non-text UI boundaries & graphical accents (SC 1.4.11 >= 3.0:1).
            let codeBorder = resolveRGBA(theme.codeBorder, under: appearance).over(page)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(codeBorder, page), 3.0,
                "\(label): codeBorder vs page")
            let codeBorderOnPanel = resolveRGBA(theme.codeBorder, under: appearance).over(codePanel)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(codeBorderOnPanel, codePanel), 3.0,
                "\(label): codeBorder vs codePanel")

            let tableBorder = resolveRGBA(theme.tableBorder, under: appearance).over(page)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(tableBorder, page), 3.0,
                "\(label): tableBorder vs page")

            let controlBorder = resolveRGBA(theme.controlBorder, under: appearance).over(page)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(controlBorder, page), 3.0,
                "\(label): controlBorder vs page")
            XCTAssertGreaterThanOrEqual(
                contrastRatio(controlBorder, controlSurface), 3.0,
                "\(label): controlBorder vs controlBackground")

            let rule = resolveRGBA(theme.ruleColor, under: appearance).over(page)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(rule, page), 3.0,
                "\(label): ruleColor vs page")

            let noteBorder = resolveRGBA(theme.noteCardBorder, under: appearance).over(page)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(noteBorder, page), 3.0,
                "\(label): noteCardBorder vs page")
            let noteAccent = resolveRGBA(theme.noteCardAccent, under: appearance).over(noteSurface)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(noteAccent, noteSurface), 3.0,
                "\(label): noteCardAccent vs noteCardBackground")

            // Checkmark on macOS Yellow accent (SC 1.4.11 >= 3.0:1).
            var yellowTheme = theme
            yellowTheme.accentColor = .systemYellow
            let yellowAccent = resolveRGBA(yellowTheme.accentColor, under: appearance)
            let yellowCheck = resolveRGBA(yellowTheme.checkmarkColor, under: appearance)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(yellowCheck, yellowAccent), 3.0,
                "\(label): checkmarkColor on systemYellow accent")

            // Text tokens (SC 1.4.3 >= 4.5:1).
            let marker = resolveRGBA(theme.markerColor, under: appearance).over(page)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(marker, page), 4.5,
                "\(label): markerColor vs page")

            let codeInk = resolveRGBA(theme.codeColor, under: appearance).over(codePanel)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(codeInk, codePanel), 4.5,
                "\(label): codeColor vs codePanel")

            let tagBg = resolveRGBA(theme.tagBackground, under: appearance).over(page)
            let tagInk = resolveRGBA(theme.tagColor, under: appearance).over(tagBg)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(tagInk, tagBg), 4.5,
                "\(label): tagColor vs tagBackground")

            for kind in HighlightKind.allCases {
                let token = resolveRGBA(theme.color(for: kind), under: appearance).over(codePanel)
                XCTAssertGreaterThanOrEqual(
                    contrastRatio(token, codePanel), 4.5,
                    "\(label): syntax \(kind) vs codePanel")
            }

            for kind in CalloutKind.allCases {
                let accent = resolveRGBA(theme.calloutAccent(kind), under: appearance)
                let calloutBg = resolveRGBA(theme.calloutBackground(kind), under: appearance).over(page)
                XCTAssertGreaterThanOrEqual(
                    contrastRatio(accent, page), 3.0,
                    "\(label): calloutAccent(\(kind)) vs page")
                XCTAssertGreaterThanOrEqual(
                    contrastRatio(accent, calloutBg), 4.5,
                    "\(label): calloutAccent(\(kind)) vs calloutBackground")
            }
        }
    }

    /// Frontmatter, HTML flow, and table cells must resolve colours against the
    /// view's `effectiveAppearance` rather than the ambient `NSAppearance`, and
    /// update cleanly across all four appearances.
    func testFrontmatterHTMLFlowAndTablesFollowViewAppearance() throws {
        let ambientDark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let ambientLight = try XCTUnwrap(NSAppearance(named: .aqua))

        let frontmatterDoc = "---\ntitle: Spec\n---\n\nBody\n"
        var lightKeyIsDark: Bool?
        ambientDark.performAsCurrentDrawingAppearance {
            let view = makeView(frontmatterDoc, appearance: .aqua)
            view.mode = .reading
            layout(view)
            if let row = allFragments(view).compactMap(\.frontmatter).first?.rows.first,
                let rgba = firstRunForegroundRGBA(row.key)
            {
                lightKeyIsDark = rgba.luminanceIsDark
            }
        }
        XCTAssertEqual(
            lightKeyIsDark, true,
            "frontmatter key in an Aqua view must resolve dark ink even under dark ambient appearance")

        let tableDoc = "| Key | Value |\n| --- | --- |\n| one | `code` |\n"
        var darkTableCellIsLight: Bool?
        ambientLight.performAsCurrentDrawingAppearance {
            let view = makeView(tableDoc, appearance: .darkAqua)
            view.mode = .reading
            layout(view)
            if let line = allFragments(view).compactMap(\.tableRow).first?.cells.first?.lines.first?.line,
                let rgba = firstRunForegroundRGBA(line)
            {
                darkTableCellIsLight = !rgba.luminanceIsDark
            }
        }
        XCTAssertEqual(
            darkTableCellIsLight, true,
            "table cell in a Dark Aqua view must resolve light ink even under light ambient appearance")

        // Flipping across all four appearances updates table cells without stale cache hits.
        let view = makeView(tableDoc, appearance: .aqua)
        view.mode = .reading
        layout(view)
        try SemanticPalette.Appearance.forEach { mode in
            view.appearance = NSAppearance(named: mode.baseName)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            layout(view)
            let line = try XCTUnwrap(
                allFragments(view).compactMap(\.tableRow).first?.cells.first?.lines.first?.line,
                "\(mode): expected table cell line")
            let rgba = try XCTUnwrap(firstRunForegroundRGBA(line))
            XCTAssertEqual(
                rgba.luminanceIsDark, !mode.isDark,
                "\(mode): table cell kept stale ink after appearance switch")
        }

        // HTML flow links resolve against the passed appearance, not ambient.
        let flow = HTMLFlow(
            alignment: .leading,
            items: [
                .run(
                    HTMLFlow.Run(
                        text: "Link", bold: false, italic: false, mono: false,
                        href: "https://example.com"))
            ],
            headingLevel: nil, rows: nil, columnSpan: 1, columnWidth: nil,
            verticalAlignment: .middle)
        var lightLinkRGBA: RGBA?
        var darkLinkRGBA: RGBA?
        ambientDark.performAsCurrentDrawingAppearance {
            let layout = HTMLFlowLayout.make(
                flow: flow, columnWidth: 320, directory: nil, theme: .standard,
                ink: .black, appearance: ambientLight)
            if case .text(let line, _) = layout.pieces.first {
                lightLinkRGBA = firstRunForegroundRGBA(line)
            }
        }
        ambientLight.performAsCurrentDrawingAppearance {
            let layout = HTMLFlowLayout.make(
                flow: flow, columnWidth: 320, directory: nil, theme: .standard,
                ink: .white, appearance: ambientDark)
            if case .text(let line, _) = layout.pieces.first {
                darkLinkRGBA = firstRunForegroundRGBA(line)
            }
        }
        XCTAssertNotNil(lightLinkRGBA)
        XCTAssertNotNil(darkLinkRGBA)
        if let l = lightLinkRGBA, let d = darkLinkRGBA {
            XCTAssertNotEqual(
                luminance(l), luminance(d), accuracy: 0.02,
                "HTMLFlowLayout link colour must follow passed appearance rather than ambient")
        }
    }

    /// `MarkdownTextView.renderContext.highContrast` reflects Increase Contrast
    /// appearances, and Mermaid renders and caches high-contrast diagrams separately.
    func testHighContrastRenderContextAndMermaidCaching() throws {
        let view = makeView("```mermaid\nflowchart LR\n  A --> B\n```\n", appearance: .aqua)
        XCTAssertFalse(view.renderContext.dark)
        XCTAssertFalse(view.renderContext.highContrast)

        for mode in [SemanticPalette.Appearance.highContrastLight, .highContrastDark] {
            mode.withContrast {
                view.appearance = NSAppearance(named: mode.baseName)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                XCTAssertEqual(view.renderContext.dark, mode.isDark, "\(mode)")
                XCTAssertTrue(view.renderContext.highContrast, "\(mode)")
            }
        }

        let source = "flowchart LR\n  A[Start] --> B[End]"
        let block = RenderedBlock(kind: .diagram, source: source)
        let renderer = RichContentRenderer()
        let standardCtx = RenderContext(
            width: 480, dark: true, highContrast: false, mathFontSize: 18, textColor: .white)
        let hcCtx = RenderContext(
            width: 480, dark: true, highContrast: true, mathFontSize: 18, textColor: .white)

        let standardReq = RenderRequest(block: block, directory: nil, context: standardCtx)
        let hcReq = RenderRequest(block: block, directory: nil, context: hcCtx)
        _ = renderer.render(standardReq)
        XCTAssertTrue(renderer.isCached(standardReq))
        XCTAssertFalse(
            renderer.isCached(hcReq),
            "high-contrast Mermaid request must not collide with standard cache entry")
        _ = renderer.render(hcReq)
        XCTAssertTrue(renderer.isCached(hcReq))
    }

    /// Runtime `NSAppearance` resolution of generated Swift tokens must satisfy
    /// WCAG 2.2 SC 1.4.3 (>= 4.5:1 for text) and SC 1.4.11 (>= 3.0:1 for UI
    /// boundaries and rules) across `.aqua`, `.darkAqua`,
    /// `.accessibilityHighContrastAqua`, and `.accessibilityHighContrastDarkAqua`.
    func testSemanticPaletteMeetsWCAGFloorsAcrossAllFourAppearances() throws {
        let theme = EditorTheme.standard

        try SemanticPalette.Appearance.forEach { mode in
            let page = page(for: mode)
            let codePanel = try resolveColor(theme.codeBackground, in: mode).over(page)
            let codePill = try resolveColor(theme.inlineCodeBackground, in: mode).over(page)
            let tagPanel = try resolveColor(theme.tagBackground, in: mode).over(page)
            let highlightPanel = try resolveColor(theme.highlightBackground, in: mode)
                .over(page)
            let controlPanel = try resolveColor(theme.controlBackground, in: mode)
                .over(page)

            // Editor text tokens (>= 4.5:1)
            let textPairs: [(String, NSColor, RGBA)] = [
                ("textColor", theme.textColor, page),
                ("secondaryColor", theme.secondaryColor, page),
                ("quoteColor", theme.quoteColor, page),
                ("markerColor", theme.markerColor, page),
                ("linkColor", theme.linkColor, page),
                ("codeColor", theme.codeColor, codePanel),
                ("codeOnPill", theme.codeColor, codePill),
                ("tagColor", theme.tagColor, tagPanel),
                ("textOnHighlight", theme.textColor, highlightPanel),
            ]
            for (label, color, backdrop) in textPairs {
                let fg = try resolveColor(color, in: mode).over(backdrop)
                let ratio = contrastRatio(fg, backdrop)
                XCTAssertGreaterThanOrEqual(
                    ratio, 4.5,
                    "\(mode) \(label): \(String(format: "%.2f", ratio)):1 < 4.5:1")
            }

            // All 11 syntax highlight kinds on code panel (>= 4.5:1)
            for kind in HighlightKind.allCases {
                let fg = try resolveColor(theme.color(for: kind), in: mode).over(codePanel)
                let ratio = contrastRatio(fg, codePanel)
                XCTAssertGreaterThanOrEqual(
                    ratio, 4.5,
                    "\(mode) syntax.\(kind): \(String(format: "%.2f", ratio)):1 < 4.5:1")
            }

            // All 14 callout accents on their callout panel (>= 4.5:1)
            for kind in CalloutKind.allCases {
                let panel = try resolveColor(theme.calloutBackground(kind), in: mode)
                    .over(page)
                let fg = try resolveColor(theme.calloutAccent(kind), in: mode).over(panel)
                let ratio = contrastRatio(fg, panel)
                XCTAssertGreaterThanOrEqual(
                    ratio, 4.5,
                    "\(mode) callout.\(kind): \(String(format: "%.2f", ratio)):1 < 4.5:1")
            }

            // UI borders, rules, and chrome fallback borders (>= 3.0:1)
            let borderPairs: [(String, NSColor, RGBA)] = [
                ("codeBorder", theme.codeBorder, page),
                ("tableBorder", theme.tableBorder, page),
                ("controlBorder", theme.controlBorder, page),
                ("controlBorderOnChip", theme.controlBorder, controlPanel),
                ("ruleColor", theme.ruleColor, page),
                ("chromeOpaqueBorder", SemanticPalette.chromeOpaqueBorder, page),
            ]
            for (label, color, backdrop) in borderPairs {
                let fg = try resolveColor(color, in: mode).over(backdrop)
                let ratio = contrastRatio(fg, backdrop)
                XCTAssertGreaterThanOrEqual(
                    ratio, 3.0,
                    "\(mode) \(label): \(String(format: "%.2f", ratio)):1 < 3.0:1")
            }

            // Note card tokens resolved for each appearance
            let noteBg = RGBA(SemanticPalette.Tokens.noteCardBackground.color(for: mode).cgColor)
                .over(page)
            let noteHeading = RGBA(SemanticPalette.Tokens.noteCardHeading.color(for: mode).cgColor)
                .over(noteBg)
            let noteBody = RGBA(SemanticPalette.Tokens.noteCardBody.color(for: mode).cgColor)
                .over(noteBg)
            let noteBorder = RGBA(SemanticPalette.Tokens.noteCardBorder.color(for: mode).cgColor)
                .over(page)
            let noteBar = RGBA(SemanticPalette.Tokens.noteCardAccentBar.color(for: mode).cgColor)
                .over(noteBg)

            XCTAssertGreaterThanOrEqual(contrastRatio(noteHeading, noteBg), 4.5)
            XCTAssertGreaterThanOrEqual(contrastRatio(noteBody, noteBg), 4.5)
            XCTAssertGreaterThanOrEqual(contrastRatio(noteBorder, page), 3.0)
            XCTAssertGreaterThanOrEqual(contrastRatio(noteBar, noteBg), 3.0)
        }
    }

    /// Checkmark ink adapts dynamically to bright user accents (such as macOS
    /// Yellow accent) as well as dark accents, always achieving >= 4.5:1.
    func testCheckmarkAdaptsToYellowAndDarkAccentsAcrossAllAppearances() throws {
        let yellowAccent = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.04, alpha: 1.0)
        let darkBlueAccent = NSColor(srgbRed: 0.04, green: 0.34, blue: 0.76, alpha: 1.0)

        try SemanticPalette.Appearance.forEach { mode in
            let yellowCheck = try resolveColor(
                EditorTheme.checkmarkColor(for: yellowAccent), in: mode)
            let yellowRatio = contrastRatio(yellowCheck, RGBA(yellowAccent.cgColor))
            XCTAssertTrue(
                yellowCheck.luminanceIsDark,
                "\(mode): checkmark on Yellow accent must choose dark ink")
            XCTAssertGreaterThanOrEqual(
                yellowRatio, 4.5,
                "\(mode): checkmark on Yellow accent ratio \(String(format: "%.2f", yellowRatio)):1 < 4.5:1")

            let blueCheck = try resolveColor(
                EditorTheme.checkmarkColor(for: darkBlueAccent), in: mode)
            let blueRatio = contrastRatio(blueCheck, RGBA(darkBlueAccent.cgColor))
            XCTAssertFalse(
                blueCheck.luminanceIsDark,
                "\(mode): checkmark on dark blue accent must choose light ink")
            XCTAssertGreaterThanOrEqual(
                blueRatio, 4.5,
                "\(mode): checkmark on dark blue accent ratio \(String(format: "%.2f", blueRatio)):1 < 4.5:1")
        }
    }

    /// The one place Increase Contrast enters the app: every palette, the
    /// terminal's and the table cache's included, goes through it. AppKit
    /// answers only from the names it is offered, so both halves matter.
    func testClassifierAsksForAndReadsTheHighContrastMatches() {
        let answers: [(NSAppearance.Name, SemanticPalette.Appearance)] = [
            (.aqua, .light),
            (.darkAqua, .dark),
            (.accessibilityHighContrastAqua, .highContrastLight),
            (.accessibilityHighContrastDarkAqua, .highContrastDark),
        ]
        XCTAssertEqual(
            Set(SemanticPalette.Appearance.matchCandidates), Set(answers.map(\.0)))
        for (answer, expected) in answers {
            XCTAssertEqual(SemanticPalette.Appearance(match: answer), expected)
        }
    }

    /// `renderContext` propagates both `dark` and `highContrast` from the
    /// view's `effectiveAppearance`.
    func testRenderContextPropagatesHighContrastAcrossAllFourAppearances() {
        SemanticPalette.Appearance.forEach { mode in
            let view = makeView("Hello\n", appearance: mode.baseName)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let ctx = view.renderContext
            XCTAssertEqual(ctx.dark, mode.isDark, "\(mode) dark mismatch")
            XCTAssertEqual(
                ctx.highContrast, mode.isHighContrast,
                "\(mode) highContrast mismatch")
        }
    }
}

@MainActor
extension MarkdownLayoutFragment {
    /// Tests read the palette through the store; a fragment without one was
    /// never handed it by the delegate, which is its own failure.
    func requirePalette(file: StaticString = #filePath, line: UInt = #line)
        -> BlockDecorationPalette
    {
        guard let store = paletteStore else {
            XCTFail("fragment has no palette store", file: file, line: line)
            return BlockDecorationPalette(theme: .standard)
        }
        return store.current
    }
}
