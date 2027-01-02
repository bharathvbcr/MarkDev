//
//  AccessibleInkContrastTests.swift
//  MarkDevKitTests
//
//  WCAG 2.2 AA for everything the editor colours or draws itself, in every
//  theme and every appearance AppKit can report — light, dark, and both
//  Increase Contrast variants, reached through `ContrastAppearance.swift`.
//
//  The sweep is one table, theme × appearance × element × surface. A new
//  colour that is added to the theme without a row here is a hole, so the
//  table is the thing to extend; a row that goes red is a real regression in
//  what a reader can see, never in the test.
//
//  Classification (WCAG 2.2): text needs 4.5:1 (SC 1.4.3); a glyph or line
//  that conveys structure or state needs 3:1 (SC 1.4.11). Hairlines that only
//  decorate a surface — a code panel's border, the zebra stripe, the table
//  header fill — are exempt, and are tested only as backdrops for the text
//  that sits on them.
//
//  The second half draws real pixels: a colour can be right in the palette
//  and still be painted black, which is what shipped.
//

import AppKit
import XCTest

@testable import MarkDevKit

@MainActor
final class AccessibleInkContrastTests: XCTestCase {

    // MARK: - Colour maths (independent of the product's own helper)

    private struct RGB {
        var r: Double, g: Double, b: Double
        func over(_ backdrop: RGB, alpha: Double) -> RGB {
            RGB(
                r: alpha * r + (1 - alpha) * backdrop.r,
                g: alpha * g + (1 - alpha) * backdrop.g,
                b: alpha * b + (1 - alpha) * backdrop.b)
        }
        var luminance: Double {
            func lin(_ v: Double) -> Double {
                v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
        }
    }

    private func ratio(_ a: RGB, _ b: RGB) -> Double {
        let x = a.luminance, y = b.luminance
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// A colour resolved against `appearance`, with its alpha.
    private func resolve(_ colour: NSColor, _ appearance: NSAppearance) -> (RGB, alpha: Double) {
        var out = (RGB(r: 0, g: 0, b: 0), alpha: 1.0)
        appearance.performAsCurrentDrawingAppearance {
            if let c = colour.usingColorSpace(.sRGB) {
                out = (
                    RGB(r: Double(c.redComponent), g: Double(c.greenComponent),
                        b: Double(c.blueComponent)),
                    Double(c.alphaComponent)
                )
            }
        }
        return out
    }

    private func resolveCG(_ colour: CGColor) -> (RGB, alpha: Double) {
        let c = colour.converted(
            to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?
            .components ?? [0, 0, 0, 1]
        return (RGB(r: Double(c[0]), g: Double(c[1]), b: Double(c[2])), Double(c.count > 3 ? c[3] : 1))
    }

    // MARK: - The matrix

    private static let themes: [(String, EditorTheme)] = [
        ("standard", .standard), ("serif", .serif), ("mono", .mono),
    ]

    private enum Surface: String, CaseIterable {
        case page, codePanel, tableHeader, tableStripe
    }

    private func surface(
        _ s: Surface, theme: EditorTheme, appearance: NSAppearance, page: RGB
    ) -> RGB {
        switch s {
        case .page: return page
        case .codePanel: return fill(theme.codeBackground, appearance, over: page)
        case .tableHeader: return fill(theme.tableHeaderBackground, appearance, over: page)
        case .tableStripe: return fill(theme.tableStripeBackground, appearance, over: page)
        }
    }

    private func fill(_ colour: NSColor, _ appearance: NSAppearance, over page: RGB) -> RGB {
        let (rgb, alpha) = resolve(colour, appearance)
        return rgb.over(page, alpha: alpha)
    }

    private struct Row {
        let element: String
        let floor: Double
        let surfaces: [Surface]
        /// The ink, as painted over the surface (alpha is honoured).
        let ink: (EditorTheme, NSAppearance) -> NSColor
    }

    private var rows: [Row] {
        let text: [Surface] = [.page, .codePanel, .tableHeader, .tableStripe]
        var rows: [Row] = [
            // Text: 4.5:1
            Row(element: "body text", floor: 4.5, surfaces: text) { t, _ in t.textColor },
            Row(element: "list bullet / ordered-list number", floor: 4.5, surfaces: text) { t, _ in t.secondaryColor },
            Row(element: "block label / footnote text / task status", floor: 4.5, surfaces: text) { t, _ in t.secondaryColor },
            Row(element: "revealed syntax marker", floor: 4.5, surfaces: text) { t, _ in t.markerColor },
            Row(element: "blockquote text", floor: 4.5, surfaces: text) { t, _ in t.quoteColor },
            Row(element: "inline code", floor: 4.5, surfaces: [.page, .codePanel]) { t, _ in t.codeColor },
            Row(element: "link", floor: 4.5, surfaces: text) { t, _ in t.linkColor },
            Row(element: "wikilink / footnote reference / formula source", floor: 4.5, surfaces: text) { t, _ in t.accentTextColor },
            // Non-text: 3:1
            Row(element: "blockquote bar", floor: 3.0, surfaces: [.page]) { t, _ in t.quoteColor },
            Row(element: "table border", floor: 3.0, surfaces: [.page, .tableHeader, .tableStripe]) { t, _ in t.tableBorder },
            Row(element: "horizontal rule", floor: 3.0, surfaces: [.page]) { t, _ in t.ruleColor },
            Row(element: "unchecked task box outline", floor: 3.0, surfaces: [.page]) { t, _ in t.checkboxUncheckedBorder },
        ]
        // Syntax-highlight tokens sit on the code panel.
        for kind in HighlightKind.allCases {
            rows.append(Row(
                element: "syntax token .\(kind)", floor: 4.5, surfaces: [.codePanel, .page]
            ) { t, _ in t.color(for: kind) })
        }
        return rows
    }

    private struct Measurement {
        let theme: String, appearance: String, element: String, surface: String
        let ratio: Double, floor: Double
        var passes: Bool { ratio >= floor }
    }

    /// What a page can be: the palette's own, and AppKit's text background,
    /// which it stands for and which shows through the unpainted view.
    private func pages(
        _ mode: SemanticPalette.Appearance, _ appearance: NSAppearance
    ) -> [(String, RGB)] {
        [
            ("palette", resolve(SemanticPalette.Tokens.page.color(for: mode), appearance).0),
            ("system", resolve(.textBackgroundColor, appearance).0),
        ]
    }

    private func measureEverything() throws -> [Measurement] {
        var all: [Measurement] = []
        for (themeName, theme) in Self.themes {
            try SemanticPalette.Appearance.forEach { mode in
                let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
                XCTAssertEqual(
                    SemanticPalette.Appearance(nsAppearance: appearance), mode,
                    "harness: \(mode) is not what gets measured")
                for (pageName, page) in pages(mode, appearance) {
                    let appearanceLabel = "\(mode)/\(pageName) page"

                    for row in rows {
                        let ink = row.ink(theme, appearance)
                        for s in row.surfaces {
                            let back = surface(s, theme: theme, appearance: appearance, page: page)
                            let (rgb, alpha) = resolve(ink, appearance)
                            all.append(Measurement(
                                theme: themeName, appearance: appearanceLabel,
                                element: row.element, surface: s.rawValue,
                                ratio: ratio(rgb.over(back, alpha: alpha), back), floor: row.floor))
                        }
                    }

                    // Inline code on its pill, everywhere a pill is drawn, bare
                    // and under a highlight, which is painted over the pill. A
                    // table row inside a callout draws no tint, so the two
                    // never stack.
                    var codeSurfaces = [Surface.page, .tableHeader, .tableStripe].map {
                        ($0.rawValue, surface($0, theme: theme, appearance: appearance, page: page))
                    }
                    for kind in CalloutKind.allCases {
                        codeSurfaces.append((
                            "callout .\(kind)",
                            fill(theme.calloutBackground(kind), appearance, over: page)))
                    }
                    var painted: [(String, NSColor, String, RGB)] = []
                    for (name, under) in codeSurfaces {
                        let pill = fill(theme.inlineCodeBackground, appearance, over: under)
                        painted.append(("inline code", theme.codeColor, "codePill on \(name)", pill))
                        painted.append((
                            "inline code in ==mark==", theme.codeColor,
                            "highlight, codePill on \(name)",
                            fill(theme.highlightBackground, appearance, over: pill)))
                    }

                    // Everything else an inline `==mark==` can hold, on the page
                    // and in a table. A tag's pill is painted over the highlight.
                    for s in [Surface.page, .tableHeader, .tableStripe] {
                        let under = surface(s, theme: theme, appearance: appearance, page: page)
                        let mark = fill(theme.highlightBackground, appearance, over: under)
                        let name = "highlight on \(s.rawValue)"
                        painted += [
                            ("text in ==mark==", theme.textColor, name, mark),
                            ("secondary text in ==mark==", theme.secondaryColor, name, mark),
                            ("blockquote text in ==mark==", theme.quoteColor, name, mark),
                            ("revealed syntax marker in ==mark==", theme.markerColor, name, mark),
                            ("link in ==mark==", theme.linkColor, name, mark),
                            ("wikilink in ==mark==", theme.accentTextColor, name, mark),
                            ("#tag in ==mark==", theme.tagColor, "tagPill, \(name)",
                             fill(theme.tagBackground, appearance, over: mark)),
                        ]
                    }
                    for (element, ink, surfaceName, back) in painted {
                        let (rgb, alpha) = resolve(ink, appearance)
                        all.append(Measurement(
                            theme: themeName, appearance: appearanceLabel,
                            element: element, surface: surfaceName,
                            ratio: ratio(rgb.over(back, alpha: alpha), back), floor: 4.5))
                    }

                    // A #tag on its own pill.
                    let pill = fill(theme.tagBackground, appearance, over: page)
                    let (tag, tagAlpha) = resolve(theme.tagColor, appearance)
                    all.append(Measurement(
                        theme: themeName, appearance: appearanceLabel, element: "#tag",
                        surface: "tagPill", ratio: ratio(tag.over(pill, alpha: tagAlpha), pill), floor: 4.5))

                    // Callouts: label text on the tint, bar against the page.
                    for kind in CalloutKind.allCases {
                        let (accent, aa) = resolve(theme.calloutAccent(kind), appearance)
                        let ink = accent.over(page, alpha: aa)
                        let tint = accent.over(page, alpha: 0.12)
                        all.append(Measurement(
                            theme: themeName, appearance: appearanceLabel,
                            element: "callout label .\(kind)", surface: "calloutTint",
                            ratio: ratio(ink, tint), floor: 4.5))
                        all.append(Measurement(
                            theme: themeName, appearance: appearanceLabel,
                            element: "callout bar .\(kind)", surface: "page",
                            ratio: ratio(ink, page), floor: 3.0))
                    }

                    // The tick on a checked box, whatever accent the user chose.
                    var palette: BlockDecorationPalette?
                    appearance.performAsCurrentDrawingAppearance {
                        palette = BlockDecorationPalette(theme: theme)
                    }
                    if let palette {
                        let accent = resolveCG(palette.accent).0
                        let tick = resolveCG(palette.checkmark).0
                        all.append(Measurement(
                            theme: themeName, appearance: appearanceLabel,
                            element: "checked-task tick", surface: "accentFill",
                            ratio: ratio(tick, accent), floor: 3.0))
                    } else {
                        XCTFail("no palette")
                    }
                }
            }
        }
        return all
    }

    /// Every theme × appearance × element × surface reaches its WCAG floor.
    func testEveryElementMeetsWCAGAAInEveryThemeAndAppearance() throws {
        let measurements = try measureEverything()
        XCTAssertGreaterThan(measurements.count, 3400, "the matrix shrank — a row was dropped")

        if let path = ProcessInfo.processInfo.environment["MARKDEV_CONTRAST_REPORT"] {
            let lines = measurements.map {
                "\($0.theme)\t\($0.appearance)\t\($0.element)\t\($0.surface)\t"
                    + String(format: "%.2f", $0.ratio) + "\t\($0.floor)\t\($0.passes ? "ok" : "FAIL")"
            }
            try lines.joined(separator: "\n").write(
                toFile: path, atomically: true, encoding: .utf8)
        }

        let failures = measurements.filter { !$0.passes }
        let report = failures.prefix(40).map {
            "\($0.theme)/\($0.appearance): \($0.element) on \($0.surface) = "
                + String(format: "%.2f", $0.ratio) + ":1 (needs \($0.floor))"
        }
        XCTAssertTrue(
            failures.isEmpty,
            "\(failures.count) of \(measurements.count) pairs below WCAG AA:\n"
                + report.joined(separator: "\n"))
    }

    /// The accent is the reader's choice, so its text ink has to hold for all
    /// of them, not only for the one this Mac is set to — and on a callout's
    /// tint too, where a wikilink is as likely as anywhere, and on a
    /// `==highlight==` laid over any of these.
    ///
    /// When a highlight goes red here, the fill is what has to change: an accent
    /// moved far enough to read on a bright one turns white on every page.
    func testAccentTextReadsForEveryAccentColourAMacOffers() throws {
        let accents: [(String, NSColor)] = [
            ("blue", .systemBlue), ("purple", .systemPurple), ("pink", .systemPink),
            ("red", .systemRed), ("orange", .systemOrange), ("yellow", .systemYellow),
            ("green", .systemGreen), ("graphite", .systemGray),
        ]
        var failures: [String] = []
        var measured = 0
        for (name, accent) in accents {
            var theme = EditorTheme.standard
            theme.accentColor = accent
            try SemanticPalette.Appearance.forEach { mode in
                let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
                let (ink, alpha) = resolve(theme.accentTextColor, appearance)
                XCTAssertEqual(alpha, 1, "\(name): translucent ink changes with what is under it")
                for (pageName, page) in pages(mode, appearance) {
                    var backs = Surface.allCases.map {
                        ($0.rawValue, surface($0, theme: theme, appearance: appearance, page: page))
                    }
                    backs.append(("highlight", fill(theme.highlightBackground, appearance, over: page)))
                    for s in [Surface.tableHeader, .tableStripe] {
                        let cell = surface(s, theme: theme, appearance: appearance, page: page)
                        backs.append((
                            "highlight on \(s.rawValue)",
                            fill(theme.highlightBackground, appearance, over: cell)))
                    }
                    for kind in CalloutKind.allCases {
                        let tint = fill(theme.calloutBackground(kind), appearance, over: page)
                        backs.append(("callout .\(kind)", tint))
                        backs.append((
                            "highlight on callout .\(kind)",
                            fill(theme.highlightBackground, appearance, over: tint)))
                    }
                    for (surfaceName, back) in backs {
                        measured += 1
                        let value = ratio(ink, back)
                        if value < 4.5 {
                            failures.append(
                                "\(name), \(mode), \(surfaceName) on the \(pageName) page: "
                                    + String(format: "%.2f", value))
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(measured, 2000, "harness: the sweep shrank")
        XCTAssertTrue(
            failures.isEmpty,
            "\(failures.count) of \(measured) below 4.5:1:\n" + failures.prefix(60).joined(separator: "\n"))
    }

    /// An accent that already reads is the reader's own colour, untouched.
    func testAccentTextLeavesAnAccentThatAlreadyReadsAlone() throws {
        let readable = NSColor(srgbRed: 0, green: 0.2, blue: 0.5, alpha: 1)
        var theme = EditorTheme.standard
        theme.accentColor = readable
        let aqua = try XCTUnwrap(NSAppearance(named: .aqua))
        SemanticPalette.Appearance.light.withContrast {
            let ink = resolve(theme.accentTextColor, aqua).0
            XCTAssertEqual(ratio(ink, resolve(readable, aqua).0), 1, accuracy: 0.001)
        }
    }

    /// Collapsed wikilinks must carry a persistent non-color cue (WCAG 2.2
    /// SC 1.4.1 / Technique G182) distinct from solid-underlined external
    /// links, with both foreground and underline ink meeting 4.5:1 (7.0:1 in
    /// High Contrast) across every macOS accent colour and appearance.
    func testWikiLinksHavePersistentDottedUnderlineDistinctFromExternalLinksWithAccessibleInk() throws {
        let accents: [(String, NSColor)] = [
            ("blue", .systemBlue), ("purple", .systemPurple), ("pink", .systemPink),
            ("red", .systemRed), ("orange", .systemOrange), ("yellow", .systemYellow),
            ("green", .systemGreen), ("graphite", .systemGray),
        ]
        let source = "See [[Target|Vault Note]] and [External](https://example.com)."
        let parsed = ParsedDocument.parse(source, extensions: .obsidianVault)
        let hidden = HiddenRanges(
            document: parsed, selection: NSRange(location: NSNotFound, length: 0), mode: .reading)
        let nsSource = source as NSString
        let wikiRange = nsSource.range(of: "Vault Note")
        let linkRange = nsSource.range(of: "External")
        XCTAssertNotEqual(wikiRange.location, NSNotFound)
        XCTAssertNotEqual(linkRange.location, NSNotFound)

        let expectedWikiStyle = NSUnderlineStyle([.single, .patternDot]).rawValue
        let expectedLinkStyle = NSUnderlineStyle.single.rawValue
        var failures: [String] = []
        var measured = 0

        for (name, accent) in accents {
            var theme = EditorTheme.standard
            theme.accentColor = accent
            let storage = NSTextStorage(string: source)
            MarkdownStyler.apply(document: parsed, hidden: hidden, to: storage, theme: theme)

            let wikiUnderline = try XCTUnwrap(
                storage.attribute(.underlineStyle, at: wikiRange.location, effectiveRange: nil) as? Int,
                "\(name): wikilink must carry an underlineStyle")
            let linkUnderline = try XCTUnwrap(
                storage.attribute(.underlineStyle, at: linkRange.location, effectiveRange: nil) as? Int,
                "\(name): external link must carry an underlineStyle")
            XCTAssertNotEqual(wikiUnderline, 0, "\(name): wikilink underlineStyle must be non-zero")
            XCTAssertEqual(wikiUnderline, expectedWikiStyle, "\(name): wikilink must use single dotted underline")
            XCTAssertEqual(linkUnderline, expectedLinkStyle, "\(name): external link must keep solid single underline")
            XCTAssertNotEqual(
                wikiUnderline, linkUnderline,
                "\(name): wikilink underline style must remain distinct from external link underline style")

            let wikiForeground = try XCTUnwrap(
                storage.attribute(.foregroundColor, at: wikiRange.location, effectiveRange: nil) as? NSColor,
                "\(name): wikilink must carry a foregroundColor")
            let wikiUnderlineColor = try XCTUnwrap(
                storage.attribute(.underlineColor, at: wikiRange.location, effectiveRange: nil) as? NSColor,
                "\(name): wikilink must carry an underlineColor")

            try SemanticPalette.Appearance.forEach { mode in
                let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
                let floor = mode.isHighContrast ? 7.0 : 4.5
                let page = resolve(SemanticPalette.Tokens.page.color(for: mode), appearance).0
                let (fgInk, fgAlpha) = resolve(wikiForeground, appearance)
                let (ulInk, ulAlpha) = resolve(wikiUnderlineColor, appearance)
                XCTAssertEqual(fgAlpha, 1, "\(name), \(mode): wikilink foreground must be opaque")
                XCTAssertEqual(ulAlpha, 1, "\(name), \(mode): wikilink underline must be opaque")

                for s in Surface.allCases {
                    let back = surface(s, theme: theme, appearance: appearance, page: page)
                    measured += 2
                    let fgRatio = ratio(fgInk, back)
                    if fgRatio < floor {
                        failures.append(
                            "\(name), \(mode), \(s.rawValue) foreground: "
                                + String(format: "%.2f", fgRatio) + " (needs \(floor))")
                    }
                    let ulRatio = ratio(ulInk, back)
                    if ulRatio < floor {
                        failures.append(
                            "\(name), \(mode), \(s.rawValue) underline: "
                                + String(format: "%.2f", ulRatio) + " (needs \(floor))")
                    }
                }
            }
        }

        XCTAssertEqual(measured, 8 * 4 * Surface.allCases.count * 2, "harness: all accent × appearance × surface pairs measured")
        XCTAssertTrue(
            failures.isEmpty,
            "\(failures.count) of \(measured) wikilink contrast checks failed:\n"
                + failures.prefix(60).joined(separator: "\n"))
    }

    /// Collapsed Markdown table cells reuse `MarkdownStyler` and bake dynamic
    /// `.underlineColor` into concrete sRGB under the view's appearance.
    func testCollapsedTableCellsPreserveAndBakeWikiLinkUnderlineAttributes() throws {
        let markdown = "| Note |\n| --- |\n| [[Target|Vault Note]] |\n"
        let expectedStyle = NSUnderlineStyle([.single, .patternDot]).rawValue

        try SemanticPalette.Appearance.forEach { mode in
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            let view = MarkdownTextView.make(theme: .standard)
            view.dialectPolicy = .obsidianVault
            view.appearance = appearance
            view.mode = .reading
            view.frame = NSRect(x: 0, y: 0, width: 520, height: 900)
            view.setMarkdown(markdown)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            view.layoutSubtreeIfNeeded()
            if let manager = view.textLayoutManager {
                manager.ensureLayout(for: manager.documentRange)
            }

            let rows = fragments(view).compactMap(\.tableRow)
            let bodyRow = try XCTUnwrap(rows.dropFirst().first, "\(mode): expected table body row")
            let cell = try XCTUnwrap(bodyRow.cells.first, "\(mode): expected table body cell")
            let expectedInk = resolve(EditorTheme.standard.accentTextColor, appearance).0

            var foundDottedUnderline = false
            for drawnLine in cell.lines {
                let runs = CTLineGetGlyphRuns(drawnLine.line) as NSArray
                for case let run as CTRun in runs {
                    guard let attrs = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any],
                        let style = attrs[.underlineStyle] as? Int,
                        style == expectedStyle
                    else { continue }
                    let underlineColor = try XCTUnwrap(
                        attrs[.underlineColor] as? NSColor,
                        "\(mode): table cell wikilink run must preserve underlineColor")
                    XCTAssertEqual(
                        underlineColor.type, .componentBased,
                        "\(mode): table cell underlineColor must be baked into a concrete color")
                    XCTAssertEqual(
                        underlineColor.colorSpace, .sRGB,
                        "\(mode): table cell underlineColor must be baked into concrete sRGB")
                    let baked = RGB(
                        r: Double(underlineColor.redComponent),
                        g: Double(underlineColor.greenComponent),
                        b: Double(underlineColor.blueComponent))
                    XCTAssertEqual(
                        ratio(baked, expectedInk), 1, accuracy: 0.001,
                        "\(mode): baked table cell underlineColor must match appearance-resolved accentTextColor")
                    foundDottedUnderline = true
                }
            }
            XCTAssertTrue(
                foundDottedUnderline,
                "\(mode): expected a collapsed table cell run with dotted wikilink underline")
        }
    }

    // MARK: - Pixels

    private func makeView(
        _ markdown: String, appearance: NSAppearance.Name, theme: EditorTheme = .standard,
        width: CGFloat = 520
    ) throws -> MarkdownTextView {
        let view = MarkdownTextView.make(theme: theme)
        view.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        view.mode = .reading
        view.frame = NSRect(x: 0, y: 0, width: width, height: 900)
        view.setMarkdown(markdown)
        // Appearance propagation for a windowless view lands on a later pass.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        view.layoutSubtreeIfNeeded()
        if let manager = view.textLayoutManager {
            manager.ensureLayout(for: manager.documentRange)
        }
        return view
    }

    private func fragments(_ view: MarkdownTextView) -> [MarkdownLayoutFragment] {
        guard let manager = view.textLayoutManager else { return [] }
        var found: [MarkdownLayoutFragment] = []
        manager.enumerateTextLayoutFragments(
            from: manager.documentRange.location, options: [.ensuresLayout]
        ) { fragment in
            if let fragment = fragment as? MarkdownLayoutFragment { found.append(fragment) }
            return true
        }
        return found
    }

    /// The view's pixels over a flat page of `page`, which the view itself
    /// never paints (the host's material shows through).
    ///
    /// Always two pixels to a point. `bitmapImageRepForCachingDisplay` follows
    /// the screen, and at one pixel (a CI runner) letters outnumber the
    /// background they sit on and a hairline is averaged with its neighbours.
    private func capture(_ view: MarkdownTextView, page: RGB) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = view.bounds.size
        if let data = rep.bitmapData {
            let r = UInt8(page.r * 255), g = UInt8(page.g * 255), b = UInt8(page.b * 255)
            for y in 0..<rep.pixelsHigh {
                let row = data + y * rep.bytesPerRow
                for x in 0..<rep.pixelsWide {
                    row[x * 4] = r; row[x * 4 + 1] = g; row[x * 4 + 2] = b; row[x * 4 + 3] = 255
                }
            }
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Highest contrast against `page` of any pixel in `rect` (view coordinates).
    private func peakContrast(in rep: NSBitmapImageRep, rect: CGRect, bounds: CGRect, page: RGB) -> Double {
        let sx = Double(rep.pixelsWide) / Double(bounds.width)
        let sy = Double(rep.pixelsHigh) / Double(bounds.height)
        var best = 1.0
        let x0 = max(0, Int(rect.minX * sx)), x1 = min(rep.pixelsWide - 1, Int(rect.maxX * sx))
        let y0 = max(0, Int(rect.minY * sy)), y1 = min(rep.pixelsHigh - 1, Int(rect.maxY * sy))
        guard x0 <= x1, y0 <= y1 else { return best }
        for y in y0...y1 {
            for x in x0...x1 {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let px = RGB(
                    r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent))
                best = max(best, ratio(px, page))
            }
        }
        return best
    }

    /// The colour covering most of `rect`: the panel or tint the label sits on.
    private func dominantColour(in rep: NSBitmapImageRep, rect: CGRect, bounds: CGRect) -> RGB {
        let sx = Double(rep.pixelsWide) / Double(bounds.width)
        let sy = Double(rep.pixelsHigh) / Double(bounds.height)
        var counts: [[Int]: Int] = [:]
        let x0 = max(0, Int(rect.minX * sx)), x1 = min(rep.pixelsWide - 1, Int(rect.maxX * sx))
        let y0 = max(0, Int(rect.minY * sy)), y1 = min(rep.pixelsHigh - 1, Int(rect.maxY * sy))
        guard x0 <= x1, y0 <= y1 else { return RGB(r: 0, g: 0, b: 0) }
        for y in y0...y1 {
            for x in x0...x1 {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let key = [Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255)]
                counts[key, default: 0] += 1
            }
        }
        let best = counts.max { $0.value < $1.value }?.key ?? [0, 0, 0]
        return RGB(r: Double(best[0]) / 255, g: Double(best[1]) / 255, b: Double(best[2]) / 255)
    }

    private func gutterRect(of fragment: MarkdownLayoutFragment, in view: MarkdownTextView) -> CGRect? {
        guard let gutter = fragment.gutterRect else { return nil }
        let origin = view.textContainerOrigin
        let frame = fragment.layoutFragmentFrame
        return gutter.offsetBy(dx: origin.x + frame.minX, dy: origin.y + frame.minY)
    }

    /// The reported bug: in dark mode the drawn bullets and ordered-list
    /// numbers were black on the dark page. Core Text draws opaque black for an
    /// attributed string with no foreground attribute — it does *not* take the
    /// context's fill colour — and the palette was right all along, which is why
    /// every palette-level test passed.
    func testDrawnListMarkersAreVisibleAgainstTheirPageInEveryAppearance() throws {
        let markdown = "- one\n- two\n  - nested\n\n1. first\n2. second\n10. tenth\n"
        try SemanticPalette.Appearance.forEach { label in
            let view = try makeView(markdown, appearance: label.baseName)
            let appearance = try XCTUnwrap(NSAppearance(named: label.baseName))
            let page = resolve(.textBackgroundColor, appearance).0
            let rep = try capture(view, page: page)

            let drawn = fragments(view).filter { $0.listMarker != nil }
            XCTAssertEqual(drawn.count, 6, "\(label): harness — every item draws a marker")
            for fragment in drawn {
                let rect = try XCTUnwrap(gutterRect(of: fragment, in: view))
                let peak = peakContrast(in: rep, rect: rect, bounds: view.bounds, page: page)
                XCTAssertGreaterThanOrEqual(
                    peak, 3.0,
                    "\(label): marker \"\(fragment.listMarker ?? "")\" peaks at "
                        + "\(String(format: "%.2f", peak)):1 against its page — it is not painted in a legible ink")
            }
        }
    }

    /// Callout labels, the language label on a fence, and every other line set
    /// through the fragment's cached Core Text lines share that path.
    func testDrawnBlockLabelsAreVisibleAgainstTheirPage() throws {
        let markdown = "> [!NOTE]\n> Something to know.\n\n```swift\nlet x = 1\n```\n"
        try SemanticPalette.Appearance.forEach { label in
            let view = try makeView(markdown, appearance: label.baseName)
            let appearance = try XCTUnwrap(NSAppearance(named: label.baseName))
            let page = resolve(.textBackgroundColor, appearance).0
            let rep = try capture(view, page: page)

            let labelled = fragments(view).filter { ($0.blockLabel ?? "").isEmpty == false }
            XCTAssertFalse(labelled.isEmpty, "\(label): harness — a label is drawn")
            for fragment in labelled {
                let origin = view.textContainerOrigin
                let frame = fragment.layoutFragmentFrame
                // The label strip: the top band of the fragment's panel.
                let panel = fragment.decorationRect
                // Only the label's own span, leading-aligned: the copy chip sits
                // at the trailing edge and would otherwise be what this measures.
                let attributed = try XCTUnwrap(CFAttributedStringCreate(
                    nil, (fragment.blockLabel ?? "") as CFString,
                    [kCTFontAttributeName: view.paletteStore.current.labelFont,
                     kCTKernAttributeName: 0.6 as CFNumber] as CFDictionary))
                let labelWidth = Double(CTLineGetTypographicBounds(
                    CTLineCreateWithAttributedString(attributed), nil, nil, nil))
                let strip = CGRect(
                    x: origin.x + frame.minX + panel.minX, y: origin.y + frame.minY + panel.minY,
                    width: MarkdownLayoutFragment.Metrics.panelInset + labelWidth + 6,
                    height: MarkdownLayoutFragment.Metrics.labelHeight + MarkdownLayoutFragment.Metrics.blockPadding)
                let backdrop = dominantColour(in: rep, rect: strip, bounds: view.bounds)
                let peak = peakContrast(in: rep, rect: strip, bounds: view.bounds, page: backdrop)
                XCTAssertGreaterThanOrEqual(
                    peak, 3.0,
                    "\(label): label \"\(fragment.blockLabel ?? "")\" peaks at "
                        + "\(String(format: "%.2f", peak)):1")
            }
        }
    }

    /// The pill behind inline code is the inline-code fill, not the fenced
    /// panel's, both where the fragment paints it and where a table cell does.
    ///
    /// Compared with the same stack painted into a blank part of the same
    /// bitmap, so the bitmap's own colour space cannot come into it.
    func testInlineCodeIsPaintedOnItsOwnPillInCalloutsAndTableHeaders() throws {
        let theme = EditorTheme.standard
        let code = "`iiiiiiiiiiiiiiii`"
        // The view is only as tall as its text; these leave blank page beside
        // them for the swatches.
        let below = "\nx\n\nx\n\nx\n\nx\n"
        let cases: [(String, String, NSColor)] = [
            ("callout", "> [!NOTE]\n> \(code)\n", theme.calloutBackground(.note)),
            ("table header", "| \(code) |\n| --- |\n| x |\n", theme.tableHeaderBackground),
        ]
        try SemanticPalette.Appearance.forEach { mode in
            guard mode.isDark else { return }
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            for (name, markdown, under) in cases {
                let view = try makeView(markdown + below, appearance: mode.baseName)
                let rep = try capture(view, page: resolve(.textBackgroundColor, appearance).0)

                var pills: [CGRect] = []
                for fragment in fragments(view) {
                    let frame = fragment.layoutFragmentFrame
                    let shift = CGPoint(
                        x: view.textContainerOrigin.x + frame.minX,
                        y: view.textContainerOrigin.y + frame.minY)
                    pills += fragment.inlineCodeRects.map { $0.offsetBy(dx: shift.x, dy: shift.y) }
                    guard let row = fragment.tableRow, let cell = row.cells.first else { continue }
                    let column = row.grid.rect(forColumn: 0, height: cell.height)
                    let panel = fragment.decorationRect
                    let x = shift.x + panel.minX + MarkdownLayoutFragment.Metrics.panelInset + column.minX
                    let y = shift.y + panel.minY + TableRowLayout.Metrics.verticalPadding
                    pills += cell.pills.map { $0.rect.offsetBy(dx: x, dy: y) }
                }
                let pill = try XCTUnwrap(
                    pills.first { $0.width > 40 }, "\(mode), \(name): harness — a pill is drawn")
                let painted = dominantColour(in: rep, rect: pill, bounds: view.bounds)

                // The new fill, then the fenced panel's, on blank page.
                let swatches = [theme.inlineCodeBackground, theme.codeBackground].enumerated().map {
                    ($0.element, NSRect(x: 300 + $0.offset * 60, y: 20, width: 40, height: 40))
                }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
                appearance.performAsCurrentDrawingAppearance {
                    for (colour, rect) in swatches {
                        for layer in [under, colour] {
                            layer.setFill()
                            NSBezierPath(rect: rect).fill()
                        }
                    }
                }
                NSGraphicsContext.restoreGraphicsState()
                let expected = swatches.map { _, rect in
                    dominantColour(
                        in: rep,
                        rect: CGRect(
                            x: rect.minX + 5, y: view.bounds.height - rect.maxY + 5,
                            width: 30, height: 30),
                        bounds: view.bounds)
                }
                XCTAssertEqual(painted.r, expected[0].r, accuracy: 0.012, "\(mode), \(name)")
                XCTAssertEqual(painted.g, expected[0].g, accuracy: 0.012, "\(mode), \(name)")
                XCTAssertEqual(painted.b, expected[0].b, accuracy: 0.012, "\(mode), \(name)")
                XCTAssertGreaterThan(
                    abs(expected[0].g - expected[1].g), 0.02,
                    "\(mode), \(name): the pill is the fenced panel's fill again")
            }
        }
    }

    // MARK: - The highlight outline

    /// In dark mode a highlight is told apart by its outline, so the outline
    /// needs 3:1 (SC 1.4.11) against the fill inside it and whatever the
    /// highlight lies on. In light mode the fill does that and none is drawn.
    func testDarkHighlightOutlineStandsOutFromBothOfItsSides() throws {
        let theme = EditorTheme.standard
        var measured = 0
        var failures: [String] = []
        try SemanticPalette.Appearance.forEach { mode in
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            let (outline, alpha) = resolve(theme.highlightBorder, appearance)
            guard mode.isDark else {
                XCTAssertEqual(alpha, 0, "\(mode): light highlights have no outline")
                return
            }
            for (pageName, page) in pages(mode, appearance) {
                var unders = Surface.allCases.map {
                    ($0.rawValue, surface($0, theme: theme, appearance: appearance, page: page))
                }
                for kind in CalloutKind.allCases {
                    unders.append((
                        "callout .\(kind)",
                        fill(theme.calloutBackground(kind), appearance, over: page)))
                }
                for (name, under) in unders {
                    let mark = fill(theme.highlightBackground, appearance, over: under)
                    let line = outline.over(mark, alpha: alpha)
                    for (side, back) in [("outside", under), ("fill", mark)] {
                        measured += 1
                        let value = ratio(line, back)
                        if value < 3 {
                            failures.append(
                                "\(mode), \(name) on the \(pageName) page, \(side): "
                                    + String(format: "%.2f", value))
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(measured, 100, "harness: the sweep shrank")
        XCTAssertEqual(failures, [])
    }

    /// Highlight pills in view coordinates: the fragments' own and table cells'.
    private func highlightPills(_ view: MarkdownTextView) -> [CGRect] {
        let padding = MarkdownLayoutFragment.Metrics.inlineCodePadding
        var pills: [CGRect] = []
        for fragment in fragments(view) {
            let frame = fragment.layoutFragmentFrame
            let x = view.textContainerOrigin.x + frame.minX
            let y = view.textContainerOrigin.y + frame.minY
            pills += fragment.highlightRects.map { $0.offsetBy(dx: x, dy: y) }
            guard let row = fragment.tableRow else { continue }
            let panel = fragment.decorationRect
            for (column, cell) in row.cells.enumerated() {
                let left = row.grid.rect(forColumn: column, height: cell.height).minX
                pills += cell.pills.filter { $0.kind == .highlight }.map {
                    $0.rect.insetBy(dx: -padding, dy: 0).offsetBy(
                        dx: x + panel.minX + MarkdownLayoutFragment.Metrics.panelInset + left,
                        dy: y + panel.minY + TableRowLayout.Metrics.verticalPadding)
                }
            }
        }
        return pills
    }

    /// The outline in pixels, wherever a highlight is painted: every line of one
    /// that wraps, a warning callout, whose tint is nearly the fill, and a table
    /// cell, which has its own drawing. Both ends are read, clear of the letters.
    func testDarkHighlightsArePaintedWithTheirOutline() throws {
        let long = String(repeating: "words ", count: 20) + "end"
        let cases: [(String, String, Int)] = [
            ("page", "a ==marked== b\n", 1),
            ("wrapped", "a ==\(long)== b\n", 2),
            ("tag at the end", "a ==marked #tag== b\n", 1),
            ("warning", "> [!WARNING]\n> a ==marked== b\n", 1),
            ("table", "| a | b |\n| --- | --- |\n| x | ==marked== |\n", 1),
        ]
        try SemanticPalette.Appearance.forEach { mode in
            guard mode.isDark else { return }
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            for (name, markdown, atLeast) in cases {
                let view = try makeView(markdown, appearance: mode.baseName)
                let rep = try capture(view, page: resolve(.textBackgroundColor, appearance).0)
                let pills = highlightPills(view)
                XCTAssertGreaterThanOrEqual(pills.count, atLeast, "\(mode), \(name): harness")
                for pill in pills {
                    let fill = dominantColour(in: rep, rect: pill, bounds: view.bounds)
                    for x in [pill.minX, pill.maxX - 1.5] {
                        let edge = CGRect(x: x, y: pill.midY - 2, width: 1.5, height: 4)
                        let peak = peakContrast(in: rep, rect: edge, bounds: view.bounds, page: fill)
                        XCTAssertGreaterThanOrEqual(
                            peak, 2.8, "\(mode), \(name): no outline at x \(x) of \(pill)")
                    }
                }
            }
        }
    }

    /// Selected words look the same inside a dark highlight as beside it, and
    /// the highlight comes back whole when the selection goes.
    func testSelectedWordsInADarkHighlightShowThePlainSelectionColour() throws {
        // Two runs of the same narrow letters, so background dominates both.
        let markdown = "iiiiiiiiiiii ==iiiiiiiiiiii llllllll==\n"
        for mode in [SemanticPalette.Appearance.dark, .highContrastDark] {
            try mode.withContrast {
                let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
                let page = resolve(.textBackgroundColor, appearance).0
                let view = try makeView(markdown, appearance: mode.baseName)
                let text = view.string as NSString
                let plain = text.range(of: "iiiiiiiiiiii")
                let marked = text.range(of: "iiiiiiiiiiii llll")
                let pill = try XCTUnwrap(highlightPills(view).first)
                let before = try capture(view, page: page)

                view.setSelectedRange(NSUnionRange(plain, NSRange(location: marked.location, length: 12)))
                let selected = try capture(view, page: page)
                let origin = view.textContainerOrigin
                // Inside the highlight's first word, then as far into the plain one.
                let inside = CGRect(x: pill.minX + 6, y: pill.minY + 4, width: 24, height: pill.height - 8)
                let outside = CGRect(x: origin.x + 6, y: inside.minY, width: 24, height: inside.height)
                let a = dominantColour(in: selected, rect: inside, bounds: view.bounds)
                let b = dominantColour(in: selected, rect: outside, bounds: view.bounds)
                XCTAssertEqual(a.r, b.r, accuracy: 0.012, "\(mode)")
                XCTAssertEqual(a.g, b.g, accuracy: 0.012, "\(mode)")
                XCTAssertEqual(a.b, b.b, accuracy: 0.012, "\(mode)")
                XCTAssertGreaterThan(ratio(b, page), 1.2, "\(mode): harness — a selection is painted")

                // The rest of the highlight keeps its fill.
                let rest = CGRect(x: pill.maxX - 20, y: inside.minY, width: 14, height: inside.height)
                let kept = dominantColour(in: selected, rect: rest, bounds: view.bounds)
                let was = dominantColour(in: before, rect: rest, bounds: view.bounds)
                XCTAssertEqual(ratio(kept, was), 1, accuracy: 0.001, "\(mode)")

                view.setSelectedRange(NSRange(location: 0, length: 0))
                let after = dominantColour(
                    in: try capture(view, page: page), rect: inside, bounds: view.bounds)
                let first = dominantColour(in: before, rect: inside, bounds: view.bounds)
                XCTAssertEqual(ratio(after, first), 1, accuracy: 0.001, "\(mode): the fill came back")
            }
        }
    }

    /// What the window has already painted, read from its layers: `capture`
    /// draws everything afresh and could not notice a missing repaint.
    private func onScreen(_ view: MarkdownTextView, page: RGB) throws -> NSBitmapImageRep {
        view.window?.displayIfNeeded()
        CATransaction.flush()
        let size = view.bounds.size
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep)).cgContext
        context.setFillColor(CGColor(srgbRed: page.r, green: page.g, blue: page.b, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        context.translateBy(x: 0, y: CGFloat(rep.pixelsHigh))
        context.scaleBy(x: 2, y: -2)
        try XCTUnwrap(view.layer, "harness: not layer-backed").render(in: context)
        return rep
    }

    /// The fragment leaves its fill out under selected words and relies on AppKit
    /// to repaint them when the selection changes. This is where that would show.
    func testChangingTheSelectionRepaintsTheHighlightOnScreen() throws {
        let view = try makeView("plain ==iiiiiiiiiiii llllllll==\n", appearance: .darkAqua)
        view.wantsLayer = true
        let window = NSWindow(
            contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = view.appearance
        window.contentView = view
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        let page = resolve(.textBackgroundColor, try XCTUnwrap(view.appearance)).0
        let pill = try XCTUnwrap(highlightPills(view).first)
        let word = CGRect(x: pill.minX + 6, y: pill.minY + 4, width: 24, height: pill.height - 8)
        func colour() throws -> RGB {
            dominantColour(in: try onScreen(view, page: page), rect: word, bounds: view.bounds)
        }
        let before = try colour()
        XCTAssertGreaterThan(before.r - before.b, 0.1, "harness: the amber fill is on screen")

        let words = (view.string as NSString).range(of: "iiiiiiiiiiii")
        view.setSelectedRanges([NSValue(range: words)], affinity: .downstream, stillSelecting: true)
        let dragging = try colour()
        XCTAssertGreaterThan(
            (before.r - before.b) - (dragging.r - dragging.b), 0.1,
            "the amber fill is still over the selection")
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(ratio(try colour(), before), 1, accuracy: 0.001, "the fill did not come back")
    }

    // MARK: - Font scaling

    /// At 200% text a wide marker ("10.") grows leftwards out of its gutter;
    /// the fragment must claim the space it is drawn in or TextKit clips it.
    func testListMarkersAreNotClippedWhenTextIsScaledTo200Percent() throws {
        let markdown = (1...12).map { "\($0). item \($0)" }.joined(separator: "\n") + "\n"
        for scale in [1.0, 1.5, 2.0] {
            let theme = EditorTheme.standard.scaled(by: CGFloat(scale))
            let view = try makeView(markdown, appearance: .aqua, theme: theme)
            let drawn = fragments(view).filter { $0.listMarker != nil }
            XCTAssertEqual(drawn.count, 12, "scale \(scale): harness")
            let palette = view.paletteStore.current
            for fragment in drawn {
                let marker = try XCTUnwrap(fragment.listMarker)
                let attributed = try XCTUnwrap(CFAttributedStringCreate(
                    nil, marker as CFString,
                    [kCTFontAttributeName: palette.listMarkerFont] as CFDictionary))
                let width = Double(CTLineGetTypographicBounds(
                    CTLineCreateWithAttributedString(attributed), nil, nil, nil))
                let gutter = try XCTUnwrap(fragment.gutterRect)
                // Where drawListMarker puts the glyphs: right-aligned, one gap
                // inside the gutter's trailing edge.
                let leftmostInk = gutter.maxX - MarkdownLayoutFragment.Metrics.listMarkerGap - width
                XCTAssertLessThanOrEqual(
                    fragment.renderingSurfaceBounds.minX, leftmostInk + 0.5,
                    "scale \(scale): marker \"\(marker)\" (\(Int(width))pt wide) is drawn outside the surface the fragment paints, so it is clipped")
            }
        }
    }

    /// The same thing in pixels: every digit of a wide number reaches the page.
    func testWideListNumbersArePaintedWhole() throws {
        let markdown = "10. ten\n\n100. hundred\n"
        let white = RGB(r: 1, g: 1, b: 1)
        for scale in [1.0, 1.5, 2.0] {
            let theme = EditorTheme.standard.scaled(by: CGFloat(scale))
            let view = try makeView(markdown, appearance: .aqua, theme: theme)
            let rep = try capture(view, page: white)
            let drawn = fragments(view).filter { $0.listMarker != nil }
            XCTAssertEqual(drawn.count, 2, "scale \(scale): harness")
            for fragment in drawn {
                let marker = try XCTUnwrap(fragment.listMarker)
                let attributed = try XCTUnwrap(CFAttributedStringCreate(
                    nil, marker as CFString,
                    [kCTFontAttributeName: view.paletteStore.current.listMarkerFont] as CFDictionary))
                let ink = CTLineGetBoundsWithOptions(
                    CTLineCreateWithAttributedString(attributed), .useGlyphPathBounds)
                let gutter = try XCTUnwrap(gutterRect(of: fragment, in: view))
                let width = CGFloat(CTLineGetTypographicBounds(
                    CTLineCreateWithAttributedString(attributed), nil, nil, nil))
                let left = gutter.maxX - MarkdownLayoutFragment.Metrics.listMarkerGap - width
                // The leading "1" alone, which is the first thing a clip takes.
                let first = CGRect(
                    x: left + ink.minX, y: gutter.minY, width: 3 * scale, height: gutter.height)
                let peak = peakContrast(in: rep, rect: first, bounds: view.bounds, page: white)
                XCTAssertGreaterThanOrEqual(
                    peak, 3,
                    "scale \(scale): the first digit of \"\(marker)\" is not on the page")
            }
        }
    }

    // MARK: - Keyboard / assistive-technology reachability

    func testTaskAndCodeBlockAreReachableThroughAccessibilityActions() throws {
        let source = "- [ ] write tests\n\n```swift\nlet x = 1\n```\n"
        let view = try makeView(source, appearance: .aqua)
        view.mode = .livePreview

        view.setSelectedRange(NSRange(location: 4, length: 0))
        let onTask = view.accessibilityCustomActions()?.map(\.name) ?? []
        XCTAssertEqual(onTask, ["Mark task as done"], "caret on a task offers the toggle, and only that")
        let toggle = try XCTUnwrap(view.accessibilityCustomActions()?.first)
        XCTAssertTrue(toggle.handler?() ?? false, "the action performs the toggle")
        XCTAssertTrue(view.markdown.hasPrefix("- [x] write tests"), "the document changed, as a click would change it")
        XCTAssertEqual(view.accessibilityCustomActions()?.map(\.name), ["Mark task as not done"])

        let code = (source as NSString).range(of: "let x = 1")
        view.setSelectedRange(NSRange(location: code.location, length: 0))
        XCTAssertEqual(view.accessibilityCustomActions()?.map(\.name), ["Copy code block"])
        NSPasteboard.general.clearContents()
        XCTAssertTrue(view.accessibilityCustomActions()?.first?.handler?() ?? false)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "let x = 1")

        view.setSelectedRange(NSRange(location: (view.markdown as NSString).length, length: 0))
        let plain = try makeView("just prose\n", appearance: .aqua)
        XCTAssertNil(plain.accessibilityCustomActions(), "no block action where there is no block to act on")
    }

    // MARK: - Reduced motion

    /// Every explicit SwiftUI animation in the app is gated on the Reduce
    /// Motion setting through `GlassTheme.motion`. A bare `.animation(.spring)`
    /// ignores the setting, so this reads the sources: the call and the gate
    /// must be within a few lines of each other.
    func testEveryAnimationIsGatedOnReduceMotion() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil))
        var ungated: [String] = []
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            if url.path.contains("/Tests/") { continue }
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated()
            where line.contains("withAnimation(") || line.contains(".animation(") {
                scanned += 1
                let window = lines[index..<min(index + 5, lines.count)].joined(separator: "\n")
                if !window.contains("motion(") && !window.contains("reduceMotion") {
                    ungated.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 20, "the scan found no animation sites — the path is wrong")
        XCTAssertTrue(ungated.isEmpty, "animation ignores Reduce Motion at: \(ungated.joined(separator: ", "))")
    }
}
