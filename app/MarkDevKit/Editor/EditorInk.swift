//
//  EditorInk.swift
//  MarkDevKit
//
//  Text ink derived from a colour the reader chose.
//
//  Every fixed colour in the editor comes from `SemanticPalette`, whose
//  contrast is checked when it is generated. The macOS accent cannot be: it is
//  whatever the reader picked, and as text most of the choices fall short of
//  WCAG 2.2 AA (the default blue is 4.02:1 on a white page). What it needs is a
//  rule rather than a value, and this is that rule.
//

import AppKit

enum EditorInk {
    /// `source` as text ink: unchanged where it already reads, otherwise moved
    /// in lightness — darker on a light page, lighter on a dark one — until it
    /// clears the target on every surface the editor lays under text.
    ///
    /// Resolved per appearance, so Increase Contrast, a flip to dark and a new
    /// accent colour each derive it again.
    nonisolated static func readable(_ source: NSColor) -> NSColor {
        NSColor(name: NSColor.Name("MarkDev.accentText")) { appearance in
            let mode = SemanticPalette.Appearance(nsAppearance: appearance)
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = source.usingColorSpace(.sRGB)
            }
            guard let base = resolved else {
                return SemanticPalette.Tokens.text.color(for: mode)
            }

            // Clear of the 4.5:1 floor (7:1 with Increase Contrast on), so
            // rounding to 8 bits cannot land underneath it.
            let target = mode.isHighContrast ? 7.2 : 4.8
            let surfaces = textSurfaces(for: mode)
            func reads(_ ink: NSColor) -> Bool {
                let l = SemanticPalette.relativeLuminance(of: ink)
                return surfaces.allSatisfy {
                    (max(l, $0) + 0.05) / (min(l, $0) + 0.05) >= target
                }
            }

            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
            base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
            // Saturation eases off on the way up, so a pale blue does not turn
            // muddy and the lightest step can reach far enough.
            func shade(_ step: Int) -> NSColor {
                let t = CGFloat(step) / CGFloat(steps)
                return NSColor(
                    colorSpace: .sRGB,
                    hue: hue,
                    saturation: mode.isDark ? saturation * (1 - 0.5 * t) : saturation,
                    brightness: mode.isDark
                        ? brightness + (1 - brightness) * t : brightness * (1 - t),
                    alpha: 1)
            }

            if reads(base) { return base }
            // Luminance only ever moves one way along the ramp, so the first
            // shade that reads can be found by halving. This runs at draw time.
            guard reads(shade(steps)) else { return mode.isDark ? .white : .black }
            var failing = 0
            var passing = steps
            while passing - failing > 1 {
                let middle = (failing + passing) / 2
                if reads(shade(middle)) { passing = middle } else { failing = middle }
            }
            return shade(passing)
        }
    }

    nonisolated private static let steps = 40

    /// Luminance of each surface accent-coloured text can sit on.
    nonisolated private static func textSurfaces(
        for mode: SemanticPalette.Appearance
    ) -> [Double] {
        let page = SemanticPalette.Tokens.page.rgba(for: mode)
        let fills = [
            SemanticPalette.Tokens.codeBackground,
            SemanticPalette.Tokens.tableHeaderBackground,
            SemanticPalette.Tokens.tableStripeBackground,
        ].map { $0.rgba(for: mode) }
        return ([page] + fills.map { over(page, $0) })
            .map { SemanticPalette.relativeLuminance(of: $0.nsColor) }
    }

    nonisolated private static func over(
        _ page: SemanticPalette.RGBA, _ fill: SemanticPalette.RGBA
    ) -> SemanticPalette.RGBA {
        SemanticPalette.RGBA(
            r: fill.r * fill.a + page.r * (1 - fill.a),
            g: fill.g * fill.a + page.g * (1 - fill.a),
            b: fill.b * fill.a + page.b * (1 - fill.a),
            a: 1)
    }
}
