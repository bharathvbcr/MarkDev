//
//  EditorInk.swift
//  MarkDevKit
//
//  Accessible ink for everything the editor draws or colours itself.
//
//  The AppKit semantic colours (`secondaryLabelColor`, `systemPink`,
//  `systemYellow`, …) are tuned for controls, not for small text on a tinted
//  panel: `secondaryLabelColor` is 3.95:1 on a white page, `systemYellow` is
//  1.4:1, and every one of them is translucent, so a draw site that replaces
//  its alpha silently changes the contrast again. Each token here is opaque
//  and was chosen to reach WCAG 2.2 AA (4.5:1 for text, 3:1 for graphics)
//  on the page *and* on every surface the editor lays under it — the code
//  panel, the table header and stripe, and a callout's own 12% tint — in all
//  four appearances AppKit can report. `AccessibleInkContrastTests` re-proves
//  that for every theme, element and appearance, so a new colour cannot slip
//  below the floor without a test going red.
//
//  `nonisolated` throughout: fragment drawing runs off the main actor, and
//  these build values from nothing but constants.
//

import AppKit

enum EditorInk {
    /// Opaque sRGB ink that resolves per appearance, including Increase
    /// Contrast. Built from hex rather than from a semantic colour so no
    /// alpha is inherited that a draw site could then multiply.
    nonisolated static func make(
        _ name: String,
        light: UInt32,
        dark: UInt32,
        highContrastLight: UInt32,
        highContrastDark: UInt32
    ) -> NSColor {
        NSColor(name: NSColor.Name(name)) { appearance in
            let match = appearance.bestMatch(from: [
                .accessibilityHighContrastAqua,
                .accessibilityHighContrastDarkAqua,
                .aqua,
                .darkAqua,
            ])
            let value: UInt32
            switch match {
            case .accessibilityHighContrastAqua: value = highContrastLight
            case .accessibilityHighContrastDarkAqua: value = highContrastDark
            case .darkAqua: value = dark
            default: value = light
            }
            return srgb(value)
        }
    }

    nonisolated private static func srgb(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
    }

    // MARK: - Neutrals

    /// Secondary text, list bullets and numbers, revealed syntax markers,
    /// block labels and glyphs: 4.8:1 or better on every editor surface.
    nonisolated static var secondary: NSColor {
        make("inkSecondary", light: 0x686868, dark: 0xA2A2A2,
             highContrastLight: 0x4D4D4D, highContrastDark: 0xC6C6C6)
    }

    /// Lines that carry structure — a thematic break, a table's grid — which
    /// WCAG holds to 3:1 as graphical objects.
    nonisolated static var graphic: NSColor {
        make("inkGraphic", light: 0x828282, dark: 0x848484,
             highContrastLight: 0x686868, highContrastDark: 0xA2A2A2)
    }

    // MARK: - Hues
    //
    // The system hues, pushed along lightness only until they clear 4.8:1 on
    // every surface (7.2:1 under Increase Contrast).

    nonisolated static var pink: NSColor {
        make("inkPink", light: 0xC4104C, dark: 0xF47BA3, highContrastLight: 0x900C38, highContrastDark: 0xF9B4CB)
    }
    nonisolated static var red: NSColor {
        make("inkRed", light: 0xC61C10, dark: 0xF48179, highContrastLight: 0x92150C, highContrastDark: 0xF9B6B1)
    }
    nonisolated static var orange: NSColor {
        make("inkOrange", light: 0xA74B0E, dark: 0xF08640, highContrastLight: 0x78360A, highContrastDark: 0xF6B990)
    }
    nonisolated static var yellow: NSColor {
        make("inkYellow", light: 0x82620B, dark: 0xEEBA2B, highContrastLight: 0x5E4708, highContrastDark: 0xEFC03E)
    }
    nonisolated static var green: NSColor {
        make("inkGreen", light: 0x0A762E, dark: 0x2BEE6C, highContrastLight: 0x075521, highContrastDark: 0x2BEE6C)
    }
    nonisolated static var teal: NSColor {
        make("inkTeal", light: 0x0A7276, dark: 0x2BE7EE, highContrastLight: 0x075255, highContrastDark: 0x2BE7EE)
    }
    nonisolated static var blue: NSColor {
        make("inkBlue", light: 0x1064C4, dark: 0x61A5F2, highContrastLight: 0x0C4990, highContrastDark: 0xA3CAF8)
    }
    nonisolated static var indigo: NSColor {
        make("inkIndigo", light: 0x2213EC, dark: 0x9E97F7, highContrastLight: 0x2113E7, highContrastDark: 0xC5C2FA)
    }
    nonisolated static var purple: NSColor {
        make("inkPurple", light: 0x9D12D9, dark: 0xD282F5, highContrastLight: 0x740DA0, highContrastDark: 0xE5B6F9)
    }

    // MARK: - System colours made readable

    /// A system colour the *user* controls, which text may nevertheless use.
    enum Source: Sendable {
        case accent, link

        fileprivate var colour: NSColor {
            switch self {
            case .accent: .controlAccentColor
            case .link: .linkColor
            }
        }
    }

    /// `source` as text ink: unchanged when it already reads, otherwise moved
    /// in lightness (darker on a light page, lighter on a dark one) until it
    /// reaches 4.8:1 on the page *and* on a table header or code panel laid
    /// over it. The accent can be yellow or graphite, so a fixed choice cannot
    /// be right; resolved per appearance, so Increase Contrast and a flip to
    /// dark re-derive it.
    nonisolated static func readable(_ name: String, _ source: Source) -> NSColor {
        NSColor(name: NSColor.Name(name)) { appearance in
            var result = NSColor.textColor
            appearance.performAsCurrentDrawingAppearance {
                let match = appearance.bestMatch(from: [
                    .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
                    .aqua, .darkAqua,
                ])
                let dark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
                let highContrast = match == .accessibilityHighContrastAqua
                    || match == .accessibilityHighContrastDarkAqua
                let target = highContrast ? 7.2 : 4.8
                guard
                    let page = NSColor.textBackgroundColor.usingColorSpace(.sRGB),
                    let base = source.colour.usingColorSpace(.sRGB)
                else { return }
                let overlay: CGFloat = dark ? 1 : 0
                let tinted = NSColor(
                    srgbRed: page.redComponent * 0.9 + overlay * 0.1,
                    green: page.greenComponent * 0.9 + overlay * 0.1,
                    blue: page.blueComponent * 0.9 + overlay * 0.1, alpha: 1)
                let surfaces = [page, tinted].map { relativeLuminance($0.cgColor) }

                func passes(_ colour: NSColor) -> Bool {
                    let l = relativeLuminance(colour.cgColor)
                    return surfaces.allSatisfy {
                        (max(l, $0) + 0.05) / (min(l, $0) + 0.05) >= target
                    }
                }
                var hue: CGFloat = 0, saturation: CGFloat = 0, lightness: CGFloat = 0
                var alpha: CGFloat = 1
                base.getHue(&hue, saturation: &saturation, brightness: &lightness, alpha: &alpha)
                // Brightness is what moves: darker for a light page, lighter
                // for a dark one. Saturation eases off on the way so a pale
                // blue does not turn into a muddy one.
                for step in 0...40 {
                    let t = CGFloat(step) / 40
                    let b = dark ? lightness + (1 - lightness) * t : lightness * (1 - t)
                    let s = dark ? saturation * (1 - 0.5 * t) : saturation
                    let candidate = NSColor(hue: hue, saturation: s, brightness: b, alpha: 1)
                    if passes(candidate) { result = candidate; return }
                }
                result = dark ? .white : .black
            }
            return result
        }
    }

    // MARK: - Choosing ink for a fill

    /// WCAG relative luminance of an sRGB-convertible colour.
    nonisolated static func relativeLuminance(_ colour: CGColor) -> Double {
        guard
            let rgb = colour.converted(
                to: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                intent: .defaultIntent, options: nil),
            let c = rgb.components, c.count >= 3
        else { return 0 }
        func linear(_ v: CGFloat) -> Double {
            let s = Double(v)
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c[0]) + 0.7152 * linear(c[1]) + 0.0722 * linear(c[2])
    }

    /// Whichever of white and near-black reads better on `fill`. The tick in
    /// a checked box sits on the *user's* accent colour, which can be yellow
    /// or graphite; a fixed white tick is invisible on the former.
    nonisolated static func legibleInk(on fill: CGColor) -> CGColor {
        let l = relativeLuminance(fill)
        let white = 1.05 / (l + 0.05)
        let black = (l + 0.05) / 0.05
        return white >= black
            ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            : CGColor(srgbRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)
    }
}
