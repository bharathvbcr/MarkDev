//
//  MarkDevLogoTests.swift
//  MarkDevKitTests
//

import CoreGraphics
import Foundation
import XCTest

@testable import MarkDevKit

/// The logo is drawn and exported from a single geometry in `MarkDevLogo`, so
/// these tests pin the rendered pixels at Dock and 16pt sizes alongside byte
/// agreement with the checked-in SVG brand assets.
final class MarkDevLogoTests: XCTestCase {
    /// A rendered logo, addressable by pixel.
    private struct Raster {
        let pixels: Int
        let bytes: [UInt8]

        /// Premultiplied-last RGBA at a *fractional* position, so tests can
        /// name a point in the geometry rather than in a specific resolution.
        func sample(_ x: CGFloat, _ y: CGFloat) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
            let px = min(pixels - 1, max(0, Int(x * CGFloat(pixels))))
            let py = min(pixels - 1, max(0, Int(y * CGFloat(pixels))))
            let i = (py * pixels + px) * 4
            return (
                CGFloat(bytes[i]) / 255, CGFloat(bytes[i + 1]) / 255,
                CGFloat(bytes[i + 2]) / 255, CGFloat(bytes[i + 3]) / 255
            )
        }

        /// Fraction of the canvas covered by the cyan/cobalt `M↓` ribbon. Both
        /// the lit mint-cyan planes and the shaded ocean/cobalt folds carry far
        /// more blue-green than red, separating the mark from both the dark
        /// midnight plate and the white `.document` sheet.
        var markCoverage: CGFloat {
            var count = 0
            for i in stride(from: 0, to: bytes.count, by: 4) where bytes[i + 3] > 200 {
                let r = CGFloat(bytes[i]) / 255
                let g = CGFloat(bytes[i + 1]) / 255
                let b = CGFloat(bytes[i + 2]) / 255
                if (g > 0.35 || b > 0.42) && b > r * 1.35 { count += 1 }
            }
            return CGFloat(count) / CGFloat(pixels * pixels)
        }

        var opaqueCoverage: CGFloat {
            var count = 0
            for i in stride(from: 3, to: bytes.count, by: 4) where bytes[i] > 200 { count += 1 }
            return CGFloat(count) / CGFloat(pixels * pixels)
        }
    }

    private func render(pixels: Int, style: MarkDevLogo.Style) throws -> Raster {
        let bytesPerRow = pixels * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * pixels)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))

        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(
                CGContext(
                    data: buffer.baseAddress,
                    width: pixels,
                    height: pixels,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            // Same flip `tools/icongen` applies: the geometry is authored in
            // SwiftUI's y-down space.
            context.translateBy(x: 0, y: CGFloat(pixels))
            context.scaleBy(x: 1, y: -1)
            MarkDevLogo.draw(
                in: context, size: CGSize(width: pixels, height: pixels), style: style
            )
        }
        return Raster(pixels: pixels, bytes: bytes)
    }

    private func plateSpace(_ x: CGFloat, _ y: CGFloat) -> (CGFloat, CGFloat) {
        let inset = (1 - 0.8047) / 2
        return (inset + x * 0.8047, inset + y * 0.8047)
    }

    func testAppStyleLeavesTheIconGridMarginTransparent() throws {
        // macOS expects the artwork inset inside its canvas; a plate bled to
        // the edge sits visibly larger than every neighbour in the Dock.
        let raster = try render(pixels: 512, style: .app)
        XCTAssertEqual(raster.sample(0.01, 0.01).a, 0, accuracy: 0.01)
        XCTAssertEqual(raster.sample(0.99, 0.99).a, 0, accuracy: 0.01)
        XCTAssertGreaterThan(raster.opaqueCoverage, 0.5)
        XCTAssertLessThan(raster.opaqueCoverage, 0.75)
    }

    func testAppStyleDrawsTheFoldedMArrowMarkOnThePlate() throws {
        let raster = try render(pixels: 512, style: .app)

        // Left vertical stem and ascending valley-to-peak ribbon: lit mint-cyan.
        let (lx, ly) = plateSpace(0.256, 0.480)
        let leftStem = raster.sample(lx, ly)
        XCTAssertEqual(leftStem.a, 1, accuracy: 0.01)
        XCTAssertGreaterThan(leftStem.g, 0.70, "left stem should be lit mint-cyan")
        XCTAssertGreaterThan(leftStem.g, leftStem.r * 1.5)

        let (ux, uy) = plateSpace(0.550, 0.385)
        let ascending = raster.sample(ux, uy)
        XCTAssertEqual(ascending.a, 1, accuracy: 0.01)
        XCTAssertGreaterThan(ascending.g, 0.70, "ascending ribbon should be lit mint-cyan")

        // Right descending arrow head: saturated sky-cobalt.
        let (ax, ay) = plateSpace(0.648, 0.635)
        let arrow = raster.sample(ax, ay)
        XCTAssertEqual(arrow.a, 1, accuracy: 0.01)
        XCTAssertGreaterThan(arrow.b, 0.65, "descending arrow should read as sky-cobalt")
        XCTAssertGreaterThan(arrow.b, arrow.r * 2.5)
        XCTAssertGreaterThan(arrow.b, arrow.g + 0.12)

        // Above the mark and below the left stem is bare midnight plate.
        let (px, py) = plateSpace(0.500, 0.120)
        let plate = raster.sample(px, py)
        XCTAssertEqual(plate.a, 1, accuracy: 0.01)
        XCTAssertLessThan(plate.g, 0.30)
        XCTAssertLessThan(plate.b, 0.40)

        XCTAssertGreaterThan(raster.markCoverage, 0.08)
    }

    func testFoldedPlanesHaveDistinctLitAndShadedDepth() throws {
        // The folded-ribbon read depends on the descending inner fold being
        // shaded well below the lit stem and ascending plane.
        let raster = try render(pixels: 512, style: .app)

        let (lx, ly) = plateSpace(0.256, 0.385)
        let lit = raster.sample(lx, ly)
        let (sx, sy) = plateSpace(0.355, 0.385)
        let shaded = raster.sample(sx, sy)

        XCTAssertEqual(lit.a, 1, accuracy: 0.01)
        XCTAssertEqual(shaded.a, 1, accuracy: 0.01)
        XCTAssertGreaterThan(
            lit.g, shaded.g + 0.30,
            "lit ribbon face must read substantially brighter than the inner fold"
        )
    }

    func testMarkSurvivesAtToolbarAndMenuBarSizes() throws {
        // 16pt is where an icon usually fails: geometry expressed in absolute
        // units, or a stroke thinner than a pixel, disappears here first.
        for pixels in [16, 32] {
            let raster = try render(pixels: pixels, style: .app)
            XCTAssertGreaterThan(
                raster.markCoverage, 0.05, "the mark vanished at \(pixels)px"
            )
        }
    }

    func testMarkStyleFillsItsCanvasWithoutAPlate() throws {
        let mark = try render(pixels: 512, style: .mark)
        let app = try render(pixels: 512, style: .app)

        // No plate: the corners stay clear.
        XCTAssertEqual(mark.sample(0.02, 0.02).a, 0, accuracy: 0.01)
        // And the mark is scaled up to use the space the plate freed.
        XCTAssertGreaterThan(mark.markCoverage, app.markCoverage)
    }

    func testDocumentStyleDrawsAFoldedPageCarryingTheMark() throws {
        let raster = try render(pixels: 512, style: .document)

        // Page, not plate: the canvas corners stay clear and the top-right
        // corner is cut away by the fold.
        XCTAssertEqual(raster.sample(0.02, 0.02).a, 0, accuracy: 0.01)
        XCTAssertEqual(
            raster.sample(0.81, 0.10).a, 0, accuracy: 0.01,
            "the folded corner should be cut out of the page")

        // The flap has to be shaded, or the fold reads as a notch.
        let flap = raster.sample(0.70, 0.20)
        let paper = raster.sample(0.30, 0.15)
        XCTAssertEqual(flap.a, 1, accuracy: 0.01)
        XCTAssertEqual(paper.a, 1, accuracy: 0.01)
        XCTAssertGreaterThan(paper.r, flap.r + 0.05)

        // And the page carries the same M↓ mark as the app icon.
        XCTAssertGreaterThan(raster.markCoverage, 0.03)
    }

    func testSVGOutputMatchesCheckedInBrandAssets() throws {
        let appSVG = MarkDevLogo.svg(style: .app)
        let markSVG = MarkDevLogo.svg(style: .mark)

        XCTAssertTrue(appSVG.hasPrefix("<svg "))
        XCTAssertTrue(appSVG.contains("</svg>"))
        XCTAssertTrue(markSVG.hasPrefix("<svg "))
        XCTAssertFalse(markSVG.contains("markdev-plate"), "mark style must omit the squircle plate")
        XCTAssertTrue(
            BoundedSVGValidator.validatesImportedAsset(
                Data(appSVG.utf8), maximumBytes: BoundedVectorImageFormat.maximumBytes
            ),
            "generated app SVG must satisfy MarkDev's strict self-contained SVG validator"
        )
        XCTAssertTrue(
            BoundedSVGValidator.validatesImportedAsset(
                Data(markSVG.utf8), maximumBytes: BoundedVectorImageFormat.maximumBytes
            ),
            "generated mark SVG must satisfy MarkDev's strict self-contained SVG validator"
        )

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let docsSVG = try String(
            contentsOf: repoRoot.appendingPathComponent("docs/assets/logo.svg"),
            encoding: .utf8
        )
        let docsMarkSVG = try String(
            contentsOf: repoRoot.appendingPathComponent("docs/assets/logo-mark.svg"),
            encoding: .utf8
        )
        let faviconSVG = try String(
            contentsOf: repoRoot.appendingPathComponent("website/favicon.svg"),
            encoding: .utf8
        )
        XCTAssertEqual(docsSVG, appSVG, "docs/assets/logo.svg drifted from MarkDevLogo.svg(style: .app)")
        XCTAssertEqual(
            docsMarkSVG, markSVG,
            "docs/assets/logo-mark.svg drifted from MarkDevLogo.svg(style: .mark)"
        )
        XCTAssertEqual(faviconSVG, appSVG, "website/favicon.svg drifted from MarkDevLogo.svg(style: .app)")
    }

    func testZeroSizedCanvasDrawsNothing() throws {
        // `Canvas` reports a zero size during layout before its frame settles;
        // the guard in `draw` is what stops that from dividing by zero.
        var bytes = [UInt8](repeating: 0, count: 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(
                CGContext(
                    data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            MarkDevLogo.draw(in: context, size: .zero, style: .app)
        }
        XCTAssertEqual(bytes, [0, 0, 0, 0])
    }
}
