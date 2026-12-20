//
//  TerminalTheme.swift
//  MarkDevKit
//
//  Appearance-aware, WCAG-compliant terminal palettes and font scaling.
//

import AppKit
import SwiftTerm

/// Resolved visual configuration for the embedded terminal.
///
/// Terminal surfaces are always opaque rather than translucent glass so
/// background windows or scrolling editor prose can never reduce text
/// contrast. Each macOS appearance variant has a curated 16-color ANSI table:
///
/// - `.light` (`.aqua`) and `.dark` (`.darkAqua`): every ANSI color and
///   default foreground meets WCAG 2.2 SC 1.4.3 (>= 4.5:1) against the
///   resolved terminal background.
/// - `.highContrastLight` (`.accessibilityHighContrastAqua`) and
///   `.highContrastDark` (`.accessibilityHighContrastDarkAqua`): every ANSI
///   color and default foreground meets WCAG 2.2 SC 1.4.6 (>= 7.0:1).
@MainActor
public struct TerminalTheme {
    public enum AppearanceVariant: String, CaseIterable, Equatable, Sendable {
        case light
        case dark
        case highContrastLight
        case highContrastDark

        public var appearanceName: NSAppearance.Name {
            switch self {
            case .light: .aqua
            case .dark: .darkAqua
            case .highContrastLight: .accessibilityHighContrastAqua
            case .highContrastDark: .accessibilityHighContrastDarkAqua
            }
        }
    }

    public struct RGB8: Equatable, Sendable {
        public let r: UInt8
        public let g: UInt8
        public let b: UInt8

        public init(_ r: UInt8, _ g: UInt8, _ b: UInt8) {
            self.r = r
            self.g = g
            self.b = b
        }

        public var nsColor: NSColor {
            NSColor(
                srgbRed: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1.0)
        }

        public var swiftTermColor: SwiftTerm.Color {
            SwiftTerm.Color(
                red: UInt16(r) * 257,
                green: UInt16(g) * 257,
                blue: UInt16(b) * 257)
        }
    }

    private struct PaletteSpec: Sendable {
        let background: RGB8
        let foreground: RGB8
        let ansi: [RGB8]
    }

    public static let defaultFontScale: CGFloat = CGFloat(EditorPreferences.defaultTerminalFontScale)
    public static let minimumFontScale: CGFloat = CGFloat(EditorPreferences.minimumTerminalFontScale)
    public static let maximumFontScale: CGFloat = CGFloat(EditorPreferences.maximumTerminalFontScale)
    public static let baseFontSize: CGFloat = EditorTheme.standard.monoFont.pointSize

    public let variant: AppearanceVariant
    public let background: NSColor
    public let foreground: NSColor
    public let ansiColors: [SwiftTerm.Color]
    public let font: NSFont

    /// Dynamic opaque terminal background color matching all four macOS appearances.
    public static let backgroundColor: NSColor = EditorTheme.adaptive(
        "terminalBackground",
        light: lightSpec.background.nsColor,
        dark: darkSpec.background.nsColor,
        highContrastLight: highContrastLightSpec.background.nsColor,
        highContrastDark: highContrastDarkSpec.background.nsColor)

    /// Dynamic opaque default terminal foreground color matching all four macOS appearances.
    public static let foregroundColor: NSColor = EditorTheme.adaptive(
        "terminalForeground",
        light: lightSpec.foreground.nsColor,
        dark: darkSpec.foreground.nsColor,
        highContrastLight: highContrastLightSpec.foreground.nsColor,
        highContrastDark: highContrastDarkSpec.foreground.nsColor)

    /// Matches an `NSAppearance` to one of the four curated terminal variants,
    /// using the same appearance matching order as ``EditorTheme/adaptive(_:light:dark:highContrastLight:highContrastDark:)``.
    public static func variant(for appearance: NSAppearance) -> AppearanceVariant {
        let match = appearance.bestMatch(from: [
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
            .aqua,
            .darkAqua,
        ])
        switch match {
        case .accessibilityHighContrastAqua:
            return .highContrastLight
        case .accessibilityHighContrastDarkAqua:
            return .highContrastDark
        case .darkAqua:
            return .dark
        default:
            return .light
        }
    }

    /// Clamps a terminal font scale factor to the supported `[0.6, 3.0]` range.
    public static func clampedFontScale(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return defaultFontScale }
        return min(max(scale, minimumFontScale), maximumFontScale)
    }

    /// Point size for the terminal font at `scale`, preserving the exact 13.5 pt
    /// default at 1.0x and scaling cleanly from 8 pt (0.6x) to 40.5 pt (3.0x).
    public static func fontPointSize(scale: CGFloat) -> CGFloat {
        let clamped = clampedFontScale(scale)
        if abs(clamped - 1.0) < 0.0001 {
            return baseFontSize
        }
        return max(((baseFontSize * clamped) * 2.0).rounded() / 2.0, 8.0)
    }

    /// Monospaced terminal font scaled by `scale`.
    public static func font(scale: CGFloat) -> NSFont {
        let base = EditorTheme.standard.monoFont
        let size = fontPointSize(scale: scale)
        return NSFont(descriptor: base.fontDescriptor, size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Resolves the concrete opaque background, foreground, 16-color ANSI table,
    /// and scaled font for `appearance`.
    public static func resolved(
        for appearance: NSAppearance,
        fontScale: CGFloat = defaultFontScale
    ) -> TerminalTheme {
        resolved(for: variant(for: appearance), fontScale: fontScale)
    }

    /// Resolves the concrete palette and scaled font for an explicit variant.
    public static func resolved(
        for variant: AppearanceVariant,
        fontScale: CGFloat = defaultFontScale
    ) -> TerminalTheme {
        let spec = paletteSpec(for: variant)
        return TerminalTheme(
            variant: variant,
            background: spec.background.nsColor,
            foreground: spec.foreground.nsColor,
            ansiColors: spec.ansi.map(\.swiftTermColor),
            font: font(scale: fontScale))
    }

    // MARK: - Curated ANSI palettes

    private static func paletteSpec(for variant: AppearanceVariant) -> PaletteSpec {
        switch variant {
        case .light: lightSpec
        case .dark: darkSpec
        case .highContrastLight: highContrastLightSpec
        case .highContrastDark: highContrastDarkSpec
        }
    }

    /// Light (`.aqua`) on opaque `#F7F7F7` — all 16 ANSI colors & fg >= 5.0:1.
    private static let lightSpec = PaletteSpec(
        background: RGB8(0xF7, 0xF7, 0xF7),
        foreground: RGB8(0x1C, 0x1C, 0x1E),
        ansi: [
            // 0..7: Black, Red, Green, Yellow, Blue, Magenta, Cyan, White
            RGB8(0x1A, 0x1A, 0x1A),
            RGB8(0xB9, 0x1C, 0x1C),
            RGB8(0x16, 0x65, 0x34),
            RGB8(0x85, 0x4D, 0x0E),
            RGB8(0x1D, 0x4E, 0xD8),
            RGB8(0x86, 0x19, 0x8F),
            RGB8(0x0E, 0x74, 0x90),
            RGB8(0x59, 0x59, 0x59),
            // 8..15: Bright Black..Bright White
            RGB8(0x4A, 0x4A, 0x4A),
            RGB8(0x99, 0x1B, 0x1B),
            RGB8(0x14, 0x53, 0x2D),
            RGB8(0x71, 0x3F, 0x12),
            RGB8(0x1E, 0x40, 0xAF),
            RGB8(0x70, 0x1A, 0x75),
            RGB8(0x15, 0x5E, 0x75),
            RGB8(0x33, 0x33, 0x33),
        ])

    /// Dark (`.darkAqua`) on opaque `#1C1C1E` — all 16 ANSI colors & fg >= 5.9:1.
    private static let darkSpec = PaletteSpec(
        background: RGB8(0x1C, 0x1C, 0x1E),
        foreground: RGB8(0xF2, 0xF2, 0xF7),
        ansi: [
            // 0..7: Black, Red, Green, Yellow, Blue, Magenta, Cyan, White
            RGB8(0x98, 0x98, 0x9D),
            RGB8(0xFF, 0x6B, 0x6B),
            RGB8(0x4A, 0xDE, 0x80),
            RGB8(0xFA, 0xCC, 0x15),
            RGB8(0x60, 0xA5, 0xFA),
            RGB8(0xE8, 0x79, 0xF9),
            RGB8(0x22, 0xD3, 0xEE),
            RGB8(0xE5, 0xE5, 0xEA),
            // 8..15: Bright Black..Bright White
            RGB8(0xAE, 0xAE, 0xB2),
            RGB8(0xFF, 0x8A, 0x8A),
            RGB8(0x86, 0xEF, 0xAC),
            RGB8(0xFD, 0xE0, 0x47),
            RGB8(0x93, 0xC5, 0xFD),
            RGB8(0xF0, 0xAB, 0xFC),
            RGB8(0x67, 0xE8, 0xF9),
            RGB8(0xFF, 0xFF, 0xFF),
        ])

    /// Increase Contrast Light (`.accessibilityHighContrastAqua`) on opaque `#FFFFFF` — all >= 8.3:1.
    private static let highContrastLightSpec = PaletteSpec(
        background: RGB8(0xFF, 0xFF, 0xFF),
        foreground: RGB8(0x00, 0x00, 0x00),
        ansi: [
            // 0..7: Black, Red, Green, Yellow, Blue, Magenta, Cyan, White
            RGB8(0x00, 0x00, 0x00),
            RGB8(0x99, 0x1B, 0x1B),
            RGB8(0x14, 0x53, 0x2D),
            RGB8(0x66, 0x3C, 0x00),
            RGB8(0x1E, 0x3A, 0x8A),
            RGB8(0x6B, 0x11, 0x6B),
            RGB8(0x0B, 0x53, 0x69),
            RGB8(0x4A, 0x4A, 0x4A),
            // 8..15: Bright Black..Bright White
            RGB8(0x3D, 0x3D, 0x3D),
            RGB8(0x7F, 0x1D, 0x1D),
            RGB8(0x0F, 0x40, 0x22),
            RGB8(0x52, 0x30, 0x00),
            RGB8(0x17, 0x2B, 0x6B),
            RGB8(0x58, 0x0D, 0x58),
            RGB8(0x08, 0x42, 0x54),
            RGB8(0x2B, 0x2B, 0x2B),
        ])

    /// Increase Contrast Dark (`.accessibilityHighContrastDarkAqua`) on opaque `#000000` — all >= 8.6:1.
    private static let highContrastDarkSpec = PaletteSpec(
        background: RGB8(0x00, 0x00, 0x00),
        foreground: RGB8(0xFF, 0xFF, 0xFF),
        ansi: [
            // 0..7: Black, Red, Green, Yellow, Blue, Magenta, Cyan, White
            RGB8(0xA6, 0xA6, 0xA6),
            RGB8(0xFF, 0x85, 0x85),
            RGB8(0x6E, 0xE7, 0xB7),
            RGB8(0xFD, 0xE0, 0x47),
            RGB8(0x93, 0xC5, 0xFD),
            RGB8(0xF0, 0xAB, 0xFC),
            RGB8(0x67, 0xE8, 0xF9),
            RGB8(0xE5, 0xE5, 0xE5),
            // 8..15: Bright Black..Bright White
            RGB8(0xBD, 0xBD, 0xBD),
            RGB8(0xFF, 0xA6, 0xA6),
            RGB8(0xA7, 0xF3, 0xD0),
            RGB8(0xFE, 0xF0, 0x8A),
            RGB8(0xBF, 0xDB, 0xFE),
            RGB8(0xF5, 0xD0, 0xFE),
            RGB8(0xA5, 0xF3, 0xFC),
            RGB8(0xFF, 0xFF, 0xFF),
        ])
}
