//
//  GraphContrastTests.swift
//  MarkDevKitTests
//
//  WCAG 2.2 AA contrast verification for Vault Graph tokens and focus
//  indicators across all four macOS appearances (light, dark,
//  highContrastLight, highContrastDark) via `ContrastAppearance.swift`.
//

import AppKit
import SwiftUI
import XCTest

@testable import MarkDevKit

@MainActor
final class GraphContrastTests: XCTestCase {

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
            func linear(_ v: Double) -> Double {
                v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
    }

    private func contrastRatio(_ a: RGB, _ b: RGB) -> Double {
        let l1 = a.luminance
        let l2 = b.luminance
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func resolve(_ colour: NSColor, _ appearance: NSAppearance) -> (RGB, alpha: Double) {
        var out = (RGB(r: 0, g: 0, b: 0), alpha: 1.0)
        appearance.performAsCurrentDrawingAppearance {
            if let c = colour.usingColorSpace(.sRGB) {
                out = (
                    RGB(
                        r: Double(c.redComponent),
                        g: Double(c.greenComponent),
                        b: Double(c.blueComponent)),
                    Double(c.alphaComponent)
                )
            }
        }
        return out
    }

    private func backdrops(
        for mode: SemanticPalette.Appearance,
        appearance: NSAppearance
    ) -> [(String, RGB)] {
        [
            ("palette page", resolve(SemanticPalette.Tokens.page.color(for: mode), appearance).0),
            ("graph canvas", resolve(SemanticPalette.Tokens.graphCanvas.color(for: mode), appearance).0),
            ("system window", resolve(.windowBackgroundColor, appearance).0),
        ]
    }

    // MARK: - Four-appearance WCAG 2.2 AA contrast sweep

    func testEveryVaultGraphTokenMeetsWCAGAAAcrossAllFourAppearances() throws {
        var failures: [String] = []
        var measured = 0

        try SemanticPalette.Appearance.forEach { mode in
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            XCTAssertEqual(
                SemanticPalette.Appearance(nsAppearance: appearance), mode,
                "harness: \(mode) is not what gets measured")

            let palette = GraphPalette(appearance: mode)
            let surfaces = backdrops(for: mode, appearance: appearance)

            // Non-text graphical objects & UI components: WCAG 2.2 SC 1.4.11 (>= 3.0:1).
            let nonTextTokens: [(String, NSColor, NSColor)] = [
                ("graphNode", palette.nodeNSColor, SemanticPalette.graphNode),
                ("graphNodeCurrent", palette.nodeCurrentNSColor, SemanticPalette.graphNodeCurrent),
                ("graphNodeDimmed", palette.nodeDimmedNSColor, SemanticPalette.graphNodeDimmed),
                (
                    "graphNodeHighlightStroke",
                    palette.nodeHighlightStrokeNSColor,
                    SemanticPalette.graphNodeHighlightStroke
                ),
                ("graphEdge", palette.edgeNSColor, SemanticPalette.graphEdge),
                ("graphEdgeHighlighted", palette.edgeHighlightedNSColor, SemanticPalette.graphEdgeHighlighted),
                ("graphEdgeDimmed", palette.edgeDimmedNSColor, SemanticPalette.graphEdgeDimmed),
                ("graphFocusRing", palette.focusRingNSColor, SemanticPalette.graphFocusRing),
            ]

            // Text elements: WCAG 2.2 SC 1.4.3 (>= 4.5:1).
            let textTokens: [(String, NSColor, NSColor)] = [
                ("graphLabel", palette.labelNSColor, SemanticPalette.graphLabel),
                ("graphLabelDimmed", palette.labelDimmedNSColor, SemanticPalette.graphLabelDimmed),
                ("graphLegend", palette.legendNSColor, SemanticPalette.graphLegend),
                ("graphWarning", palette.warningNSColor, SemanticPalette.graphWarning),
            ]

            let checks: [(Double, [(String, NSColor, NSColor)])] = [
                (3.0, nonTextTokens),
                (4.5, textTokens),
            ]

            for (floor, group) in checks {
                for (name, resolvedColor, dynamicColor) in group {
                    let (fg, alpha) = resolve(resolvedColor, appearance)
                    XCTAssertEqual(
                        alpha, 1.0, accuracy: 0.001,
                        "\(mode): \(name) must be opaque so translucent glass does not erode contrast")

                    let (dynFG, dynAlpha) = resolve(dynamicColor, appearance)
                    XCTAssertEqual(dynAlpha, alpha, accuracy: 0.001, "\(mode): dynamic \(name) alpha mismatch")
                    XCTAssertEqual(dynFG.r, fg.r, accuracy: 0.001, "\(mode): dynamic \(name) red mismatch")
                    XCTAssertEqual(dynFG.g, fg.g, accuracy: 0.001, "\(mode): dynamic \(name) green mismatch")
                    XCTAssertEqual(dynFG.b, fg.b, accuracy: 0.001, "\(mode): dynamic \(name) blue mismatch")

                    for (surfaceName, bg) in surfaces {
                        measured += 1
                        let ratio = contrastRatio(fg.over(bg, alpha: alpha), bg)
                        if ratio < floor {
                            failures.append(
                                "\(mode): \(name) on \(surfaceName) = "
                                    + String(format: "%.2f", ratio) + ":1 (needs \(floor):1)")
                        }
                    }
                }
            }

            // Dual-stroke node focus ring: outer ring must contrast >= 3.0:1 against its inner halo.
            let (ring, ringAlpha) = resolve(palette.focusRingNSColor, appearance)
            let (halo, haloAlpha) = resolve(palette.focusHaloNSColor, appearance)
            XCTAssertEqual(haloAlpha, 1.0, accuracy: 0.001, "\(mode): graphFocusHalo must be opaque")
            measured += 1
            let haloRatio = contrastRatio(ring.over(halo, alpha: ringAlpha), halo)
            if haloRatio < 3.0 {
                failures.append(
                    "\(mode): graphFocusRing on graphFocusHalo = "
                        + String(format: "%.2f", haloRatio) + ":1 (needs 3.0:1)")
            }
        }

        XCTAssertGreaterThanOrEqual(measured, 148, "harness: the Vault Graph contrast matrix shrank")
        XCTAssertTrue(
            failures.isEmpty,
            "\(failures.count) of \(measured) Vault Graph pairs below WCAG 2.2 AA:\n"
                + failures.joined(separator: "\n"))
    }

    func testIncreaseContrastStrengthensVaultGraphTokens() throws {
        let pairs: [(SemanticPalette.Appearance, SemanticPalette.Appearance)] = [
            (.light, .highContrastLight),
            (.dark, .highContrastDark),
        ]

        for (standard, highContrast) in pairs {
            let stdPalette = GraphPalette(appearance: standard)
            let hcPalette = GraphPalette(appearance: highContrast)

            XCTAssertNotEqual(
                stdPalette.nodeNSColor, hcPalette.nodeNSColor,
                "\(highContrast) must strengthen graphNode relative to \(standard)")
            XCTAssertNotEqual(
                stdPalette.edgeNSColor, hcPalette.edgeNSColor,
                "\(highContrast) must strengthen graphEdge relative to \(standard)")
            XCTAssertNotEqual(
                stdPalette.labelDimmedNSColor, hcPalette.labelDimmedNSColor,
                "\(highContrast) must strengthen graphLabelDimmed relative to \(standard)")
            XCTAssertNotEqual(
                stdPalette.focusRingNSColor, hcPalette.focusRingNSColor,
                "\(highContrast) must strengthen graphFocusRing relative to \(standard)")
        }
    }

    // MARK: - Appearance & focus target resolution

    func testGraphViewMapsAllFourColorSchemeAndContrastCombinations() {
        XCTAssertEqual(
            GraphView.paletteAppearance(colorScheme: .light, colorSchemeContrast: .standard),
            .light)
        XCTAssertEqual(
            GraphView.paletteAppearance(colorScheme: .dark, colorSchemeContrast: .standard),
            .dark)
        XCTAssertEqual(
            GraphView.paletteAppearance(colorScheme: .light, colorSchemeContrast: .increased),
            .highContrastLight)
        XCTAssertEqual(
            GraphView.paletteAppearance(colorScheme: .dark, colorSchemeContrast: .increased),
            .highContrastDark)
    }

    func testFocusedNodePathTargetsSingleNodeOnlyWhenCanvasIsFocused() {
        XCTAssertNil(
            GraphView.focusedNodePath(isCanvasFocused: false, selected: "a.md", current: "b.md"))
        XCTAssertEqual(
            GraphView.focusedNodePath(isCanvasFocused: true, selected: "a.md", current: "b.md"),
            "a.md")
        XCTAssertEqual(
            GraphView.focusedNodePath(isCanvasFocused: true, selected: nil, current: "b.md"),
            "b.md")
        XCTAssertNil(
            GraphView.focusedNodePath(isCanvasFocused: true, selected: nil, current: nil))
    }

    // MARK: - Source contract

    func testGraphViewObservesColorSchemeContrastAndAvoidsFocusRegressions() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("app/MarkDevKit/Vault/GraphView.swift"),
            encoding: .utf8)

        XCTAssertTrue(
            source.contains("@Environment(\\.colorSchemeContrast)"),
            "GraphView must observe colorSchemeContrast so Increase Contrast updates immediately")
        XCTAssertFalse(
            source.contains(".focusEffectDisabled()"),
            "GraphView must not suppress the native macOS focus indicator (WCAG 2.2 SC 2.4.7 / F78)")
        XCTAssertFalse(
            source.contains("Color.accentColor.opacity(0.7)"),
            "GraphView must not draw a translucent accent canvas focus border")
        XCTAssertFalse(
            source.contains("let isFocusedNode ="),
            "GraphView must not duplicate the focused node ring stroke")
    }
}
