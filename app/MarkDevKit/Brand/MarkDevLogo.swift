//
//  MarkDevLogo.swift
//  MarkDevKit
//
//  The MarkDev mark, drawn and exported from a single geometry.
//

import CoreGraphics
import Foundation

/// The MarkDev logo: a four-plane folded `M↓` ribbon on a midnight squircle plate.
///
/// This is the **single source of truth** for the mark. It unites the `M` and
/// downward arrow `↓` of Markdown into one continuous ribbon:
/// - `tools/icongen` rasterises `.app` and `.document` into `Assets.xcassets`
///   and `DocumentIcon.icns` (`just icons`),
/// - `tools/icongen --brand` writes the tracked `docs/assets/logo.png`,
///   `docs/assets/logo.svg`, `docs/assets/logo-mark.svg`, and
///   `website/favicon.svg` (`just brand`), and
/// - `MarkDevLogoView` draws it live inside the app's chrome.
public enum MarkDevLogo {
    public enum Style: Sendable {
        /// Midnight squircle plate and folded `M↓` mark together — the app icon,
        /// README emblem, favicon, and sidebar brand chip.
        case app
        /// The folded `M↓` mark alone on transparency, sized to fill its canvas.
        case mark
        /// A folded sheet carrying the mark — the Finder icon for a `.md` file.
        ///
        /// macOS will not compose this one for us: `net.daringfireball.markdown`
        /// is owned by the system's own CoreTypes bundle, so a `UTTypeIcons`
        /// declaration from this app registers *inactive* and is never read.
        /// The document icon has to be real artwork attached to the app's
        /// document-type claim.
        case document
    }

    /// Draws the logo centred in `size`, in a **y-down** coordinate space
    /// (top-left origin), matching SwiftUI's `GraphicsContext`. A y-up bitmap
    /// context must flip its CTM before calling — `tools/icongen` does.
    public static func draw(in ctx: CGContext, size: CGSize, style: Style = .app) {
        let side = min(size.width, size.height)
        guard side > 0 else { return }
        let canvas = CGRect(
            x: (size.width - side) / 2,
            y: (size.height - side) / 2,
            width: side,
            height: side
        )

        switch style {
        case .app:
            let plate = canvas.insetBy(dx: side * plateInset, dy: side * plateInset)
            drawPlate(in: ctx, rect: plate)
            drawMark(in: ctx, box: plate)
        case .mark:
            drawMark(in: ctx, box: markBox(fitting: canvas))
        case .document:
            drawPage(in: ctx, canvas: canvas)
        }
    }

    /// Emits a self-contained SVG document from the same normalised geometry and
    /// sRGB stops used by ``draw(in:size:style:)``.
    ///
    /// Uses presentation attributes and `#fragment` references only (no XML
    /// processing instructions, `<style>`, or inline `style`), so the output
    /// satisfies `BoundedSVGValidator.validatesImportedAsset` as well as browser
    /// and GitHub renderers.
    public static func svg(style: Style = .app) -> String {
        let side: CGFloat = 512
        let canvas = CGRect(x: 0, y: 0, width: side, height: side)

        switch style {
        case .app:
            let plate = canvas.insetBy(dx: side * plateInset, dy: side * plateInset)
            let rimInset = plate.width * plateRimInset
            let rimRect = plate.insetBy(dx: rimInset, dy: rimInset)
            let rimWidth = plate.width * plateRimWidth
            let glowPt = CGPoint(
                x: plate.minX + plate.width * glowCenter.x,
                y: plate.minY + plate.height * glowCenter.y
            )
            let glowR = plate.width * glowRadius
            return """
                <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512" role="img" aria-labelledby="markdev-title">
                  <title id="markdev-title">MarkDev</title>
                  <defs>
                    <clipPath id="markdev-plate-clip">
                      <path d="\(svgSquirclePath(in: plate, steps: 120))"/>
                    </clipPath>
                    <linearGradient id="markdev-plate" x1="\(fmt(plate.midX))" y1="\(fmt(plate.minY))" x2="\(fmt(plate.midX))" y2="\(fmt(plate.maxY))" gradientUnits="userSpaceOnUse">
                      <stop offset="0" stop-color="\(plateTop.hex)"/>
                      <stop offset="1" stop-color="\(plateBottom.hex)"/>
                    </linearGradient>
                    <radialGradient id="markdev-glow" cx="\(fmt(glowPt.x))" cy="\(fmt(glowPt.y))" r="\(fmt(glowR))" gradientUnits="userSpaceOnUse">
                      <stop offset="0" stop-color="\(plateGlow.hex)" stop-opacity="\(fmtAlpha(plateGlow.a))"/>
                      <stop offset="1" stop-color="\(plateGlow.hex)" stop-opacity="0"/>
                    </radialGradient>
                \(svgMarkGradients(in: plate))
                  </defs>
                  <g clip-path="url(#markdev-plate-clip)">
                    <rect x="\(fmt(plate.minX))" y="\(fmt(plate.minY))" width="\(fmt(plate.width))" height="\(fmt(plate.height))" fill="url(#markdev-plate)"/>
                    <rect x="\(fmt(plate.minX))" y="\(fmt(plate.minY))" width="\(fmt(plate.width))" height="\(fmt(plate.height))" fill="url(#markdev-glow)"/>
                  </g>
                  <path d="\(svgSquirclePath(in: rimRect, steps: 120))" fill="none" stroke="\(plateRim.hex)" stroke-opacity="\(fmtAlpha(plateRim.a))" stroke-width="\(fmt(rimWidth))"/>
                \(svgMarkPaths(in: plate))
                </svg>

                """

        case .mark:
            let box = markBox(fitting: canvas)
            return """
                <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512" role="img" aria-labelledby="markdev-mark-title">
                  <title id="markdev-mark-title">MarkDev</title>
                  <defs>
                \(svgMarkGradients(in: box))
                  </defs>
                \(svgMarkPaths(in: box))
                </svg>

                """

        case .document:
            let page = pageRect(in: canvas)
            let fold = page.width * foldSize
            let stroke = max(canvas.width * 0.006, 0.75)
            let markArea = documentMarkArea(in: page)
            let box = markBox(fitting: markArea)
            let bodyD = [
                "M\(fmt(page.minX)) \(fmt(page.minY))",
                "L\(fmt(page.maxX - fold)) \(fmt(page.minY))",
                "L\(fmt(page.maxX)) \(fmt(page.minY + fold))",
                "L\(fmt(page.maxX)) \(fmt(page.maxY))",
                "L\(fmt(page.minX)) \(fmt(page.maxY))Z",
            ].joined()
            let flapD = [
                "M\(fmt(page.maxX - fold)) \(fmt(page.minY))",
                "L\(fmt(page.maxX)) \(fmt(page.minY + fold))",
                "L\(fmt(page.maxX - fold)) \(fmt(page.minY + fold))Z",
            ].joined()
            return """
                <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512" role="img" aria-labelledby="markdev-doc-title">
                  <title id="markdev-doc-title">MarkDev Markdown Document</title>
                  <defs>
                    <linearGradient id="markdev-paper" x1="\(fmt(page.midX))" y1="\(fmt(page.minY))" x2="\(fmt(page.midX))" y2="\(fmt(page.maxY))" gradientUnits="userSpaceOnUse">
                      <stop offset="0" stop-color="\(paperTop.hex)"/>
                      <stop offset="1" stop-color="\(paperBottom.hex)"/>
                    </linearGradient>
                \(svgMarkGradients(in: box))
                  </defs>
                  <path d="\(bodyD)" fill="url(#markdev-paper)" stroke="\(paperEdge.hex)" stroke-width="\(fmt(stroke))"/>
                  <path d="\(flapD)" fill="\(foldShade.hex)"/>
                \(svgMarkPaths(in: box))
                </svg>

                """
        }
    }

    // MARK: - Proportions

    /// macOS icon grid: the artwork occupies ~80% of the canvas, the rest is
    /// the breathing room the Dock and Finder expect around every icon.
    private static let plateSpan: CGFloat = 0.8047
    private static let plateInset: CGFloat = (1 - plateSpan) / 2
    private static let plateRimInset: CGFloat = 0.0055
    private static let plateRimWidth: CGFloat = 0.010
    private static let glowCenter = CGPoint(x: 0.50, y: 0.48)
    private static let glowRadius: CGFloat = 0.72

    /// Folded `M↓` ribbon coordinates in `0..1` box-relative space.
    ///
    /// Chosen so the complete silhouette (`minX = 0.202 .. maxX = 0.798`,
    /// `minY = 0.235 .. maxY = 0.765`) has its geometric midpoint at `(0.5, 0.5)`.
    private static let ribbonWidth: CGFloat = 0.108
    private static let leftX: CGFloat = 0.202
    private static let valleyX: CGFloat = 0.398
    private static let rightX: CGFloat = 0.594
    private static let topY: CGFloat = 0.235
    private static let valleyY: CGFloat = 0.535
    private static let stemBottomY: CGFloat = 0.710
    private static let arrowShoulderY: CGFloat = 0.575
    private static let arrowWingHalf: CGFloat = 0.150
    private static let arrowTipY: CGFloat = 0.765

    private static var arrowCenterX: CGFloat { rightX + ribbonWidth / 2 }

    /// Exact bounds of the finished `M↓` mark in box-relative coordinates.
    private static var markBounds: CGRect {
        let minX = leftX
        let maxX = arrowCenterX + arrowWingHalf
        let minY = topY
        let maxY = arrowTipY
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The virtual plate box that makes the plate-less mark fill `canvas`.
    private static func markBox(fitting canvas: CGRect) -> CGRect {
        let bounds = markBounds
        let padding: CGFloat = 0.92
        let scale = min(padding / bounds.width, padding / bounds.height)
        let side = canvas.width * scale
        let centre = CGPoint(x: bounds.midX * side, y: bounds.midY * side)
        return CGRect(
            x: canvas.midX - centre.x,
            y: canvas.midY - centre.y,
            width: side,
            height: side
        )
    }

    // MARK: - Palette

    private struct RGBA: Sendable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        var cgColor: CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: a)
        }

        var transparent: CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: 0)
        }

        var hex: String {
            let ri = Int((min(max(r, 0), 1) * 255).rounded())
            let gi = Int((min(max(g, 0), 1) * 255).rounded())
            let bi = Int((min(max(b, 0), 1) * 255).rounded())
            return String(format: "#%02x%02x%02x", ri, gi, bi)
        }
    }

    private static let plateTop = RGBA(0.075, 0.118, 0.208)
    private static let plateBottom = RGBA(0.031, 0.047, 0.094)
    private static let plateGlow = RGBA(0.220, 0.741, 0.973, 0.22)
    private static let plateRim = RGBA(1, 1, 1, 0.15)

    private static let foldTop = RGBA(0.078, 0.490, 0.665)
    private static let foldBottom = RGBA(0.043, 0.290, 0.455)
    private static let arrowTop = RGBA(0.220, 0.745, 0.975)
    private static let arrowBottom = RGBA(0.055, 0.510, 0.775)
    private static let litTop = RGBA(0.545, 0.975, 0.905)
    private static let litBottom = RGBA(0.155, 0.815, 0.765)

    private static func gradient(_ from: CGColor, _ to: CGColor) -> CGGradient? {
        CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [from, to] as CFArray,
            locations: [0, 1]
        )
    }

    // MARK: - Plate

    private static func drawPlate(in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        ctx.addPath(squircle(in: rect))
        ctx.clip()

        if let base = gradient(plateTop.cgColor, plateBottom.cgColor) {
            ctx.drawLinearGradient(
                base,
                start: CGPoint(x: rect.midX, y: rect.minY),
                end: CGPoint(x: rect.midX, y: rect.maxY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        let center = CGPoint(
            x: rect.minX + rect.width * glowCenter.x,
            y: rect.minY + rect.height * glowCenter.y
        )
        if let glow = gradient(plateGlow.cgColor, plateGlow.transparent) {
            ctx.drawRadialGradient(
                glow,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: rect.width * glowRadius,
                options: []
            )
        }
        ctx.restoreGState()

        ctx.saveGState()
        let inset = rect.width * plateRimInset
        ctx.addPath(squircle(in: rect.insetBy(dx: inset, dy: inset)))
        ctx.setStrokeColor(plateRim.cgColor)
        ctx.setLineWidth(rect.width * plateRimWidth)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// A superellipse rather than a rounded rectangle: circular corners read
    /// as visibly "pinched" next to the system's icons at Dock size.
    private static func squircle(in rect: CGRect, exponent: CGFloat = 5, steps: Int = 360) -> CGPath {
        let path = CGMutablePath()
        for (index, point) in squirclePoints(in: rect, exponent: exponent, steps: steps).enumerated() {
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }

    private static func squirclePoints(in rect: CGRect, exponent: CGFloat = 5, steps: Int) -> [CGPoint] {
        let a = rect.width / 2
        let b = rect.height / 2
        return (0..<steps).map { i in
            let t = 2 * CGFloat.pi * CGFloat(i) / CGFloat(steps)
            let c = cos(t)
            let s = sin(t)
            return CGPoint(
                x: rect.midX + a * copysign(pow(abs(c), 2 / exponent), c),
                y: rect.midY + b * copysign(pow(abs(s), 2 / exponent), s)
            )
        }
    }

    // MARK: - Document page

    /// Page proportions, as fractions of the icon canvas. Portrait and inset,
    /// the way every other document icon in a Finder window is.
    private static let pageSize = CGSize(width: 0.64, height: 0.82)
    /// Size of the turned-down corner, as a fraction of the page width.
    private static let foldSize: CGFloat = 0.26

    private static let paperTop = RGBA(1, 1, 1)
    private static let paperBottom = RGBA(0.925, 0.937, 0.957)
    private static let paperEdge = RGBA(0.741, 0.769, 0.812)
    private static let foldShade = RGBA(0.831, 0.855, 0.890)

    private static func pageRect(in canvas: CGRect) -> CGRect {
        CGRect(
            x: canvas.midX - canvas.width * pageSize.width / 2,
            y: canvas.midY - canvas.height * pageSize.height / 2,
            width: canvas.width * pageSize.width,
            height: canvas.height * pageSize.height
        )
    }

    private static func documentMarkArea(in page: CGRect) -> CGRect {
        CGRect(
            x: page.minX + page.width * 0.15,
            y: page.minY + page.height * 0.35,
            width: page.width * 0.70,
            height: page.height * 0.46
        )
    }

    private static func drawPage(in ctx: CGContext, canvas: CGRect) {
        let page = pageRect(in: canvas)
        let fold = page.width * foldSize

        // Body, with the top-right corner cut away for the fold.
        let body = CGMutablePath()
        body.move(to: CGPoint(x: page.minX, y: page.minY))
        body.addLine(to: CGPoint(x: page.maxX - fold, y: page.minY))
        body.addLine(to: CGPoint(x: page.maxX, y: page.minY + fold))
        body.addLine(to: CGPoint(x: page.maxX, y: page.maxY))
        body.addLine(to: CGPoint(x: page.minX, y: page.maxY))
        body.closeSubpath()

        ctx.saveGState()
        ctx.addPath(body)
        ctx.clip()
        if let paper = gradient(paperTop.cgColor, paperBottom.cgColor) {
            ctx.drawLinearGradient(
                paper,
                start: CGPoint(x: page.midX, y: page.minY),
                end: CGPoint(x: page.midX, y: page.maxY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        // The turned-down corner, shaded so the fold reads as a fold rather
        // than a notch cut out of the page.
        let flap = CGMutablePath()
        flap.move(to: CGPoint(x: page.maxX - fold, y: page.minY))
        flap.addLine(to: CGPoint(x: page.maxX, y: page.minY + fold))
        flap.addLine(to: CGPoint(x: page.maxX - fold, y: page.minY + fold))
        flap.closeSubpath()
        ctx.addPath(flap)
        ctx.setFillColor(foldShade.cgColor)
        ctx.fillPath()

        // Hairline edge. Scaled to the canvas so it stays a hairline at every
        // size instead of vanishing at 16pt or turning into a frame at 512.
        ctx.addPath(body)
        ctx.setStrokeColor(paperEdge.cgColor)
        ctx.setLineWidth(max(canvas.width * 0.006, 0.75))
        ctx.strokePath()

        // The mark, sitting in the lower two-thirds where a document icon's
        // format badge belongs.
        drawMark(in: ctx, box: markBox(fitting: documentMarkArea(in: page)))
    }

    // MARK: - Folded M↓ Ribbon Mark

    private static func map(_ x: CGFloat, _ y: CGFloat, in box: CGRect) -> CGPoint {
        CGPoint(x: box.minX + x * box.width, y: box.minY + y * box.height)
    }

    private static func descendingFoldPoints(in box: CGRect) -> [CGPoint] {
        [
            map(leftX, topY, in: box),
            map(leftX + ribbonWidth, topY, in: box),
            map(valleyX + ribbonWidth, valleyY, in: box),
            map(valleyX, valleyY, in: box),
        ]
    }

    private static func descendingArrowPoints(in box: CGRect) -> [CGPoint] {
        let cx = arrowCenterX
        return [
            map(rightX, topY, in: box),
            map(rightX + ribbonWidth, topY, in: box),
            map(rightX + ribbonWidth, arrowShoulderY, in: box),
            map(cx + arrowWingHalf, arrowShoulderY, in: box),
            map(cx, arrowTipY, in: box),
            map(cx - arrowWingHalf, arrowShoulderY, in: box),
            map(rightX, arrowShoulderY, in: box),
        ]
    }

    private static func leftStemPoints(in box: CGRect) -> [CGPoint] {
        [
            map(leftX, topY, in: box),
            map(leftX + ribbonWidth, topY, in: box),
            map(leftX + ribbonWidth, stemBottomY, in: box),
            map(leftX, stemBottomY, in: box),
        ]
    }

    private static func ascendingFoldPoints(in box: CGRect) -> [CGPoint] {
        [
            map(valleyX, valleyY, in: box),
            map(valleyX + ribbonWidth, valleyY, in: box),
            map(rightX + ribbonWidth, topY, in: box),
            map(rightX, topY, in: box),
        ]
    }

    private static func polygon(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        for (index, point) in points.enumerated() {
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }

    private static func fillLinear(
        in ctx: CGContext,
        path: CGPath,
        from: RGBA,
        to: RGBA,
        start: CGPoint,
        end: CGPoint
    ) {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if let grad = gradient(from.cgColor, to.cgColor) {
            ctx.drawLinearGradient(
                grad,
                start: start,
                end: end,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()
    }

    private static func drawMark(in ctx: CGContext, box: CGRect) {
        // 1. Shaded inner fold from top-left peak down into the central valley.
        fillLinear(
            in: ctx,
            path: polygon(descendingFoldPoints(in: box)),
            from: foldTop,
            to: foldBottom,
            start: map(leftX + ribbonWidth / 2, topY, in: box),
            end: map(valleyX + ribbonWidth / 2, valleyY, in: box)
        )

        // 2. Right descending shaft and arrowhead (↓).
        fillLinear(
            in: ctx,
            path: polygon(descendingArrowPoints(in: box)),
            from: arrowTop,
            to: arrowBottom,
            start: map(arrowCenterX, topY, in: box),
            end: map(arrowCenterX, arrowTipY, in: box)
        )

        // 3. Lit front planes: left vertical stem and valley-to-peak ascent.
        let litStart = map(0.40, topY, in: box)
        let litEnd = map(0.40, stemBottomY, in: box)
        fillLinear(
            in: ctx,
            path: polygon(leftStemPoints(in: box)),
            from: litTop,
            to: litBottom,
            start: litStart,
            end: litEnd
        )
        fillLinear(
            in: ctx,
            path: polygon(ascendingFoldPoints(in: box)),
            from: litTop,
            to: litBottom,
            start: litStart,
            end: litEnd
        )
    }

    // MARK: - SVG Formatting Helpers

    private static func fmt(_ value: CGFloat) -> String {
        String(format: "%.2f", Double(value))
    }

    private static func fmtAlpha(_ value: CGFloat) -> String {
        String(format: "%.2f", Double(value))
    }

    private static func svgPolygonPath(_ points: [CGPoint]) -> String {
        points.enumerated().map { index, point in
            "\(index == 0 ? "M" : "L")\(fmt(point.x)) \(fmt(point.y))"
        }.joined() + "Z"
    }

    private static func svgSquirclePath(in rect: CGRect, steps: Int) -> String {
        svgPolygonPath(squirclePoints(in: rect, steps: steps))
    }

    private static func svgMarkGradients(in box: CGRect) -> String {
        let foldStart = map(leftX + ribbonWidth / 2, topY, in: box)
        let foldEnd = map(valleyX + ribbonWidth / 2, valleyY, in: box)
        let arrowStart = map(arrowCenterX, topY, in: box)
        let arrowEnd = map(arrowCenterX, arrowTipY, in: box)
        let litStart = map(0.40, topY, in: box)
        let litEnd = map(0.40, stemBottomY, in: box)
        return """
            <linearGradient id="markdev-fold" x1="\(fmt(foldStart.x))" y1="\(fmt(foldStart.y))" x2="\(fmt(foldEnd.x))" y2="\(fmt(foldEnd.y))" gradientUnits="userSpaceOnUse">
              <stop offset="0" stop-color="\(foldTop.hex)"/>
              <stop offset="1" stop-color="\(foldBottom.hex)"/>
            </linearGradient>
            <linearGradient id="markdev-arrow" x1="\(fmt(arrowStart.x))" y1="\(fmt(arrowStart.y))" x2="\(fmt(arrowEnd.x))" y2="\(fmt(arrowEnd.y))" gradientUnits="userSpaceOnUse">
              <stop offset="0" stop-color="\(arrowTop.hex)"/>
              <stop offset="1" stop-color="\(arrowBottom.hex)"/>
            </linearGradient>
            <linearGradient id="markdev-lit" x1="\(fmt(litStart.x))" y1="\(fmt(litStart.y))" x2="\(fmt(litEnd.x))" y2="\(fmt(litEnd.y))" gradientUnits="userSpaceOnUse">
              <stop offset="0" stop-color="\(litTop.hex)"/>
              <stop offset="1" stop-color="\(litBottom.hex)"/>
            </linearGradient>
        """
    }

    private static func svgMarkPaths(in box: CGRect) -> String {
        let foldD = svgPolygonPath(descendingFoldPoints(in: box))
        let arrowD = svgPolygonPath(descendingArrowPoints(in: box))
        let stemD = svgPolygonPath(leftStemPoints(in: box))
        let upD = svgPolygonPath(ascendingFoldPoints(in: box))
        return """
          <path d="\(foldD)" fill="url(#markdev-fold)"/>
          <path d="\(arrowD)" fill="url(#markdev-arrow)"/>
          <path d="\(stemD)\(upD)" fill="url(#markdev-lit)"/>
        """
    }
}
