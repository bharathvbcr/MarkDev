//
//  SemanticPalette.generated.swift
//  MarkDevKit
//
//  GENERATED FILE — DO NOT EDIT DIRECTLY.
//  Source: contracts/theme/semantic_palette.json
//  Generator: python3 tools/theme/generate_palette.py --generate
//

import AppKit

/// Cross-layer semantic color tokens generated from `contracts/theme/semantic_palette.json`.
///
/// Zero runtime disk I/O: all four macOS appearances (`light`, `dark`,
/// `highContrastLight`, `highContrastDark`) are compiled directly into static
/// sRGB tables and resolved dynamically against the active `NSAppearance`.
public enum SemanticPalette {
    /// Four-state appearance matching macOS Light, Dark, and Increase Contrast modes.
    public enum Appearance: UInt8, CaseIterable, Sendable {
        case light = 0
        case dark = 1
        case highContrastLight = 2
        case highContrastDark = 3

        public init(dark: Bool, highContrast: Bool) {
            switch (dark, highContrast) {
            case (false, false): self = .light
            case (true, false): self = .dark
            case (false, true): self = .highContrastLight
            case (true, true): self = .highContrastDark
            }
        }

        /// Stands in for macOS Increase Contrast while set, for tests.
        ///
        /// AppKit offers no way to make a high-contrast appearance: the
        /// high-contrast names are only for `bestMatch(from:)`, which returns
        /// them for `.aqua` and `.darkAqua` while the user has the setting on.
        @TaskLocal static var increaseContrastOverride: Bool?

        public init(nsAppearance: NSAppearance) {
            let matched = Self(match: nsAppearance.bestMatch(from: Self.matchCandidates))
            self.init(
                dark: matched.isDark,
                highContrast: Self.increaseContrastOverride ?? matched.isHighContrast)
        }

        /// What to ask `bestMatch(from:)` for: leave the high-contrast names out
        /// and AppKit can only answer with the standard ones.
        static var matchCandidates: [NSAppearance.Name] {
            [
                .accessibilityHighContrastAqua,
                .accessibilityHighContrastDarkAqua,
                .aqua,
                .darkAqua,
            ]
        }

        /// Reads AppKit's answer to ``matchCandidates``.
        init(match: NSAppearance.Name?) {
            switch match {
            case .accessibilityHighContrastAqua:
                self = .highContrastLight
            case .accessibilityHighContrastDarkAqua:
                self = .highContrastDark
            case .darkAqua:
                self = .dark
            default:
                self = .light
            }
        }

        public var isDark: Bool {
            self == .dark || self == .highContrastDark
        }

        public var isHighContrast: Bool {
            self == .highContrastLight || self == .highContrastDark
        }
    }

    /// Concrete sRGB components for one token in one appearance.
    public struct RGBA: Sendable, Equatable {
        public let r: CGFloat
        public let g: CGFloat
        public let b: CGFloat
        public let a: CGFloat

        public var nsColor: NSColor {
            NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    /// Quad of sRGB values across all four appearances.
    public struct Token: Sendable, Equatable {
        public let name: String
        public let light: RGBA
        public let dark: RGBA
        public let highContrastLight: RGBA
        public let highContrastDark: RGBA

        public func rgba(for appearance: Appearance) -> RGBA {
            switch appearance {
            case .light: light
            case .dark: dark
            case .highContrastLight: highContrastLight
            case .highContrastDark: highContrastDark
            }
        }

        public func color(for appearance: Appearance) -> NSColor {
            rgba(for: appearance).nsColor
        }

        public var dynamicColor: NSColor {
            let token = self
            return NSColor(name: NSColor.Name("MarkDev.\(name)")) { appearance in
                token.color(for: Appearance(nsAppearance: appearance))
            }
        }
    }

    public static let calloutFillAlpha: CGFloat = 0.120000

    public enum Tokens {
        public static let page = Token(
            name: "page",
            light: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            dark: RGBA(r: 0.117647, g: 0.117647, b: 0.117647, a: 1.000000),
            highContrastLight: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            highContrastDark: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 1.000000)
        )
        public static let text = Token(
            name: "text",
            light: RGBA(r: 0.113725, g: 0.113725, b: 0.121569, a: 1.000000),
            dark: RGBA(r: 0.956863, g: 0.956863, b: 0.960784, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000)
        )
        public static let secondary = Token(
            name: "secondary",
            light: RGBA(r: 0.321569, g: 0.321569, b: 0.356863, a: 1.000000),
            dark: RGBA(r: 0.705882, g: 0.705882, b: 0.737255, a: 1.000000),
            highContrastLight: RGBA(r: 0.200000, g: 0.200000, b: 0.219608, a: 1.000000),
            highContrastDark: RGBA(r: 0.847059, g: 0.847059, b: 0.878431, a: 1.000000)
        )
        public static let quote = Token(
            name: "quote",
            light: RGBA(r: 0.321569, g: 0.321569, b: 0.356863, a: 1.000000),
            dark: RGBA(r: 0.705882, g: 0.705882, b: 0.737255, a: 1.000000),
            highContrastLight: RGBA(r: 0.200000, g: 0.200000, b: 0.219608, a: 1.000000),
            highContrastDark: RGBA(r: 0.847059, g: 0.847059, b: 0.878431, a: 1.000000)
        )
        public static let marker = Token(
            name: "marker",
            light: RGBA(r: 0.349020, g: 0.349020, b: 0.384314, a: 1.000000),
            dark: RGBA(r: 0.658824, g: 0.658824, b: 0.698039, a: 1.000000),
            highContrastLight: RGBA(r: 0.227451, g: 0.227451, b: 0.250980, a: 1.000000),
            highContrastDark: RGBA(r: 0.811765, g: 0.811765, b: 0.847059, a: 1.000000)
        )
        public static let code = Token(
            name: "code",
            light: RGBA(r: 0.705882, g: 0.137255, b: 0.094118, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 0.501961, b: 0.439216, a: 1.000000),
            highContrastLight: RGBA(r: 0.560784, g: 0.101961, b: 0.070588, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.631373, b: 0.596078, a: 1.000000)
        )
        public static let codeBackground = Token(
            name: "codeBackground",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.047059),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.078431),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.078431),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.121569)
        )
        public static let inlineCodeBackground = Token(
            name: "inlineCodeBackground",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.047059),
            dark: RGBA(r: 0.254902, g: 0.254902, b: 0.254902, a: 0.501961),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.078431),
            highContrastDark: RGBA(r: 0.321569, g: 0.321569, b: 0.321569, a: 0.419608)
        )
        public static let codeBorder = Token(
            name: "codeBorder",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.431373),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.450980),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.701961),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.721569)
        )
        public static let link = Token(
            name: "link",
            light: RGBA(r: 0.035294, g: 0.341176, b: 0.764706, a: 1.000000),
            dark: RGBA(r: 0.431373, g: 0.709804, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.239216, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.580392, g: 0.800000, b: 1.000000, a: 1.000000)
        )
        public static let tag = Token(
            name: "tag",
            light: RGBA(r: 0.043137, g: 0.400000, b: 0.415686, a: 1.000000),
            dark: RGBA(r: 0.321569, g: 0.819608, b: 0.776471, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.301961, b: 0.309804, a: 1.000000),
            highContrastDark: RGBA(r: 0.478431, g: 0.921569, b: 0.878431, a: 1.000000)
        )
        public static let tagBackground = Token(
            name: "tagBackground",
            light: RGBA(r: 0.043137, g: 0.400000, b: 0.415686, a: 0.101961),
            dark: RGBA(r: 0.321569, g: 0.819608, b: 0.776471, a: 0.141176),
            highContrastLight: RGBA(r: 0.000000, g: 0.301961, b: 0.309804, a: 0.121569),
            highContrastDark: RGBA(r: 0.478431, g: 0.921569, b: 0.878431, a: 0.180392)
        )
        public static let highlightBackground = Token(
            name: "highlightBackground",
            light: RGBA(r: 0.992157, g: 0.901961, b: 0.541176, a: 0.549020),
            dark: RGBA(r: 0.290196, g: 0.223529, b: 0.000000, a: 0.701961),
            highContrastLight: RGBA(r: 0.992157, g: 0.878431, b: 0.278431, a: 0.600000),
            highContrastDark: RGBA(r: 0.352941, g: 0.270588, b: 0.000000, a: 0.701961)
        )
        public static let highlightBorder = Token(
            name: "highlightBorder",
            light: RGBA(r: 0.992157, g: 0.901961, b: 0.541176, a: 0.000000),
            dark: RGBA(r: 0.980392, g: 0.800000, b: 0.082353, a: 0.600000),
            highContrastLight: RGBA(r: 0.992157, g: 0.878431, b: 0.278431, a: 0.000000),
            highContrastDark: RGBA(r: 0.980392, g: 0.800000, b: 0.082353, a: 0.800000)
        )
        public static let tableHeaderBackground = Token(
            name: "tableHeaderBackground",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.070588),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.101961),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.121569),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.160784)
        )
        public static let tableStripeBackground = Token(
            name: "tableStripeBackground",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.031373),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.050980),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.050980),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.078431)
        )
        public static let tableBorder = Token(
            name: "tableBorder",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.431373),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.450980),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.701961),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.721569)
        )
        public static let controlBackground = Token(
            name: "controlBackground",
            light: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.921569),
            dark: RGBA(r: 0.239216, g: 0.239216, b: 0.258824, a: 0.901961),
            highContrastLight: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            highContrastDark: RGBA(r: 0.109804, g: 0.109804, b: 0.125490, a: 1.000000)
        )
        public static let controlHighlight = Token(
            name: "controlHighlight",
            light: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            dark: RGBA(r: 0.321569, g: 0.321569, b: 0.349020, a: 1.000000),
            highContrastLight: RGBA(r: 0.949020, g: 0.949020, b: 0.960784, a: 1.000000),
            highContrastDark: RGBA(r: 0.180392, g: 0.180392, b: 0.203922, a: 1.000000)
        )
        public static let controlBorder = Token(
            name: "controlBorder",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.450980),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.521569),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.721569),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.800000)
        )
        public static let rule = Token(
            name: "rule",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.431373),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.450980),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.701961),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.721569)
        )
        public static let checkboxUncheckedBorder = Token(
            name: "checkboxUncheckedBorder",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.560784),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.600000),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.800000),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.850980)
        )
        public static let htmlBadgeFill = Token(
            name: "htmlBadgeFill",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.078431),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.109804),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.101961),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.149020)
        )
        public static let noteCardBackground = Token(
            name: "noteCardBackground",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.050980),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.078431),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.070588),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.101961)
        )
        public static let noteCardBorder = Token(
            name: "noteCardBorder",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.431373),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.450980),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.701961),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.721569)
        )
        public static let noteCardAccentBar = Token(
            name: "noteCardAccentBar",
            light: RGBA(r: 0.035294, g: 0.341176, b: 0.764706, a: 1.000000),
            dark: RGBA(r: 0.431373, g: 0.709804, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.239216, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.580392, g: 0.800000, b: 1.000000, a: 1.000000)
        )
        public static let noteCardHeading = Token(
            name: "noteCardHeading",
            light: RGBA(r: 0.247059, g: 0.247059, b: 0.274510, a: 1.000000),
            dark: RGBA(r: 0.831373, g: 0.831373, b: 0.862745, a: 1.000000),
            highContrastLight: RGBA(r: 0.121569, g: 0.121569, b: 0.141176, a: 1.000000),
            highContrastDark: RGBA(r: 0.917647, g: 0.917647, b: 0.941176, a: 1.000000)
        )
        public static let noteCardBody = Token(
            name: "noteCardBody",
            light: RGBA(r: 0.113725, g: 0.113725, b: 0.121569, a: 1.000000),
            dark: RGBA(r: 0.956863, g: 0.956863, b: 0.960784, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000)
        )
        public static let syntaxKeyword = Token(
            name: "syntaxKeyword",
            light: RGBA(r: 0.701961, g: 0.113725, b: 0.356863, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 0.478431, b: 0.658824, a: 1.000000),
            highContrastLight: RGBA(r: 0.600000, g: 0.058824, b: 0.239216, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.607843, b: 0.752941, a: 1.000000)
        )
        public static let syntaxString = Token(
            name: "syntaxString",
            light: RGBA(r: 0.705882, g: 0.137255, b: 0.094118, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 0.513725, b: 0.470588, a: 1.000000),
            highContrastLight: RGBA(r: 0.580392, g: 0.078431, b: 0.047059, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.635294, b: 0.600000, a: 1.000000)
        )
        public static let syntaxNumber = Token(
            name: "syntaxNumber",
            light: RGBA(r: 0.603922, g: 0.290196, b: 0.000000, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 0.705882, b: 0.329412, a: 1.000000),
            highContrastLight: RGBA(r: 0.478431, g: 0.211765, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.784314, b: 0.458824, a: 1.000000)
        )
        public static let syntaxComment = Token(
            name: "syntaxComment",
            light: RGBA(r: 0.321569, g: 0.321569, b: 0.356863, a: 1.000000),
            dark: RGBA(r: 0.705882, g: 0.705882, b: 0.737255, a: 1.000000),
            highContrastLight: RGBA(r: 0.200000, g: 0.200000, b: 0.219608, a: 1.000000),
            highContrastDark: RGBA(r: 0.847059, g: 0.847059, b: 0.878431, a: 1.000000)
        )
        public static let syntaxFunction = Token(
            name: "syntaxFunction",
            light: RGBA(r: 0.043137, g: 0.341176, b: 0.815686, a: 1.000000),
            dark: RGBA(r: 0.486275, g: 0.752941, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.239216, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.611765, g: 0.815686, b: 1.000000, a: 1.000000)
        )
        public static let syntaxType = Token(
            name: "syntaxType",
            light: RGBA(r: 0.039216, g: 0.400000, b: 0.384314, a: 1.000000),
            dark: RGBA(r: 0.360784, g: 0.839216, b: 0.800000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.301961, b: 0.290196, a: 1.000000),
            highContrastDark: RGBA(r: 0.478431, g: 0.921569, b: 0.878431, a: 1.000000)
        )
        public static let syntaxConstant = Token(
            name: "syntaxConstant",
            light: RGBA(r: 0.431373, g: 0.196078, b: 0.721569, a: 1.000000),
            dark: RGBA(r: 0.788235, g: 0.611765, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.325490, g: 0.109804, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.854902, g: 0.721569, b: 1.000000, a: 1.000000)
        )
        public static let syntaxVariable = Token(
            name: "syntaxVariable",
            light: RGBA(r: 0.113725, g: 0.113725, b: 0.121569, a: 1.000000),
            dark: RGBA(r: 0.956863, g: 0.956863, b: 0.960784, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000)
        )
        public static let syntaxOperator = Token(
            name: "syntaxOperator",
            light: RGBA(r: 0.247059, g: 0.231373, b: 0.709804, a: 1.000000),
            dark: RGBA(r: 0.647059, g: 0.705882, b: 0.988235, a: 1.000000),
            highContrastLight: RGBA(r: 0.156863, g: 0.137255, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.760784, g: 0.800000, b: 1.000000, a: 1.000000)
        )
        public static let syntaxPunctuation = Token(
            name: "syntaxPunctuation",
            light: RGBA(r: 0.321569, g: 0.321569, b: 0.356863, a: 1.000000),
            dark: RGBA(r: 0.705882, g: 0.705882, b: 0.737255, a: 1.000000),
            highContrastLight: RGBA(r: 0.200000, g: 0.200000, b: 0.219608, a: 1.000000),
            highContrastDark: RGBA(r: 0.847059, g: 0.847059, b: 0.878431, a: 1.000000)
        )
        public static let syntaxAttribute = Token(
            name: "syntaxAttribute",
            light: RGBA(r: 0.490196, g: 0.321569, b: 0.000000, a: 1.000000),
            dark: RGBA(r: 0.960784, g: 0.815686, b: 0.380392, a: 1.000000),
            highContrastLight: RGBA(r: 0.368627, g: 0.235294, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.878431, b: 0.509804, a: 1.000000)
        )
        public static let calloutBlue = Token(
            name: "calloutBlue",
            light: RGBA(r: 0.035294, g: 0.341176, b: 0.764706, a: 1.000000),
            dark: RGBA(r: 0.486275, g: 0.752941, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.239216, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.611765, g: 0.815686, b: 1.000000, a: 1.000000)
        )
        public static let calloutGreen = Token(
            name: "calloutGreen",
            light: RGBA(r: 0.066667, g: 0.419608, b: 0.188235, a: 1.000000),
            dark: RGBA(r: 0.368627, g: 0.850980, b: 0.541176, a: 1.000000),
            highContrastLight: RGBA(r: 0.031373, g: 0.321569, b: 0.133333, a: 1.000000),
            highContrastDark: RGBA(r: 0.501961, g: 0.921569, b: 0.643137, a: 1.000000)
        )
        public static let calloutPurple = Token(
            name: "calloutPurple",
            light: RGBA(r: 0.431373, g: 0.196078, b: 0.721569, a: 1.000000),
            dark: RGBA(r: 0.788235, g: 0.611765, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.325490, g: 0.109804, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.854902, g: 0.721569, b: 1.000000, a: 1.000000)
        )
        public static let calloutOrange = Token(
            name: "calloutOrange",
            light: RGBA(r: 0.603922, g: 0.290196, b: 0.000000, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 0.705882, b: 0.329412, a: 1.000000),
            highContrastLight: RGBA(r: 0.478431, g: 0.211765, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.784314, b: 0.458824, a: 1.000000)
        )
        public static let calloutRed = Token(
            name: "calloutRed",
            light: RGBA(r: 0.705882, g: 0.137255, b: 0.094118, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 0.513725, b: 0.470588, a: 1.000000),
            highContrastLight: RGBA(r: 0.580392, g: 0.078431, b: 0.047059, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.635294, b: 0.600000, a: 1.000000)
        )
        public static let calloutTeal = Token(
            name: "calloutTeal",
            light: RGBA(r: 0.039216, g: 0.400000, b: 0.384314, a: 1.000000),
            dark: RGBA(r: 0.360784, g: 0.839216, b: 0.800000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.301961, b: 0.290196, a: 1.000000),
            highContrastDark: RGBA(r: 0.478431, g: 0.921569, b: 0.878431, a: 1.000000)
        )
        public static let calloutYellow = Token(
            name: "calloutYellow",
            light: RGBA(r: 0.478431, g: 0.321569, b: 0.000000, a: 1.000000),
            dark: RGBA(r: 0.960784, g: 0.815686, b: 0.380392, a: 1.000000),
            highContrastLight: RGBA(r: 0.368627, g: 0.235294, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.878431, b: 0.509804, a: 1.000000)
        )
        public static let calloutPink = Token(
            name: "calloutPink",
            light: RGBA(r: 0.678431, g: 0.113725, b: 0.368627, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 0.509804, b: 0.698039, a: 1.000000),
            highContrastLight: RGBA(r: 0.560784, g: 0.054902, b: 0.278431, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.619608, b: 0.776471, a: 1.000000)
        )
        public static let calloutIndigo = Token(
            name: "calloutIndigo",
            light: RGBA(r: 0.247059, g: 0.231373, b: 0.709804, a: 1.000000),
            dark: RGBA(r: 0.647059, g: 0.705882, b: 0.988235, a: 1.000000),
            highContrastLight: RGBA(r: 0.156863, g: 0.137255, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.760784, g: 0.800000, b: 1.000000, a: 1.000000)
        )
        public static let calloutGray = Token(
            name: "calloutGray",
            light: RGBA(r: 0.294118, g: 0.333333, b: 0.388235, a: 1.000000),
            dark: RGBA(r: 0.721569, g: 0.741176, b: 0.780392, a: 1.000000),
            highContrastLight: RGBA(r: 0.180392, g: 0.203922, b: 0.239216, a: 1.000000),
            highContrastDark: RGBA(r: 0.831373, g: 0.847059, b: 0.878431, a: 1.000000)
        )
        public static let checkmarkLightInk = Token(
            name: "checkmarkLightInk",
            light: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000)
        )
        public static let checkmarkDarkInk = Token(
            name: "checkmarkDarkInk",
            light: RGBA(r: 0.078431, g: 0.078431, b: 0.078431, a: 1.000000),
            dark: RGBA(r: 0.078431, g: 0.078431, b: 0.078431, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 1.000000)
        )
        public static let chromeOpaqueBorder = Token(
            name: "chromeOpaqueBorder",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.439216),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.470588),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.721569),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.768627)
        )
        public static let chromeMaterialBorder = Token(
            name: "chromeMaterialBorder",
            light: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.431373),
            dark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.450980),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 0.701961),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 0.721569)
        )
        public static let mermaidCanvas = Token(
            name: "mermaidCanvas",
            light: RGBA(r: 0.980392, g: 0.984314, b: 0.988235, a: 1.000000),
            dark: RGBA(r: 0.094118, g: 0.094118, b: 0.105882, a: 1.000000),
            highContrastLight: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            highContrastDark: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 1.000000)
        )
        public static let mermaidNodeBg = Token(
            name: "mermaidNodeBg",
            light: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            dark: RGBA(r: 0.152941, g: 0.152941, b: 0.164706, a: 1.000000),
            highContrastLight: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000),
            highContrastDark: RGBA(r: 0.078431, g: 0.078431, b: 0.094118, a: 1.000000)
        )
        public static let mermaidNodeStroke = Token(
            name: "mermaidNodeStroke",
            light: RGBA(r: 0.035294, g: 0.341176, b: 0.764706, a: 1.000000),
            dark: RGBA(r: 0.376471, g: 0.772549, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.239216, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.560784, g: 0.815686, b: 1.000000, a: 1.000000)
        )
        public static let mermaidAccentStroke = Token(
            name: "mermaidAccentStroke",
            light: RGBA(r: 0.039216, g: 0.400000, b: 0.384314, a: 1.000000),
            dark: RGBA(r: 0.290196, g: 0.870588, b: 0.666667, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.301961, b: 0.290196, a: 1.000000),
            highContrastDark: RGBA(r: 0.447059, g: 0.941176, b: 0.760784, a: 1.000000)
        )
        public static let mermaidMutedStroke = Token(
            name: "mermaidMutedStroke",
            light: RGBA(r: 0.341176, g: 0.376471, b: 0.415686, a: 1.000000),
            dark: RGBA(r: 0.631373, g: 0.631373, b: 0.666667, a: 1.000000),
            highContrastLight: RGBA(r: 0.200000, g: 0.200000, b: 0.219608, a: 1.000000),
            highContrastDark: RGBA(r: 0.831373, g: 0.831373, b: 0.862745, a: 1.000000)
        )
        public static let mermaidBorder = Token(
            name: "mermaidBorder",
            light: RGBA(r: 0.431373, g: 0.466667, b: 0.505882, a: 1.000000),
            dark: RGBA(r: 0.611765, g: 0.639216, b: 0.686275, a: 1.000000),
            highContrastLight: RGBA(r: 0.200000, g: 0.200000, b: 0.219608, a: 1.000000),
            highContrastDark: RGBA(r: 0.831373, g: 0.831373, b: 0.862745, a: 1.000000)
        )
        public static let mermaidSubtle = Token(
            name: "mermaidSubtle",
            light: RGBA(r: 0.952941, g: 0.956863, b: 0.964706, a: 1.000000),
            dark: RGBA(r: 0.125490, g: 0.125490, b: 0.141176, a: 1.000000),
            highContrastLight: RGBA(r: 0.941176, g: 0.949020, b: 0.960784, a: 1.000000),
            highContrastDark: RGBA(r: 0.070588, g: 0.070588, b: 0.086275, a: 1.000000)
        )
        public static let mermaidText = Token(
            name: "mermaidText",
            light: RGBA(r: 0.121569, g: 0.137255, b: 0.156863, a: 1.000000),
            dark: RGBA(r: 0.956863, g: 0.956863, b: 0.960784, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.000000, b: 0.000000, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 1.000000, b: 1.000000, a: 1.000000)
        )
        public static let mermaidMuted = Token(
            name: "mermaidMuted",
            light: RGBA(r: 0.321569, g: 0.352941, b: 0.396078, a: 1.000000),
            dark: RGBA(r: 0.721569, g: 0.721569, b: 0.760784, a: 1.000000),
            highContrastLight: RGBA(r: 0.180392, g: 0.203922, b: 0.239216, a: 1.000000),
            highContrastDark: RGBA(r: 0.862745, g: 0.862745, b: 0.894118, a: 1.000000)
        )
        public static let mermaidEdge = Token(
            name: "mermaidEdge",
            light: RGBA(r: 0.035294, g: 0.341176, b: 0.764706, a: 1.000000),
            dark: RGBA(r: 0.376471, g: 0.772549, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.239216, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.560784, g: 0.815686, b: 1.000000, a: 1.000000)
        )
        public static let mermaidEdgeAccent = Token(
            name: "mermaidEdgeAccent",
            light: RGBA(r: 0.066667, g: 0.419608, b: 0.188235, a: 1.000000),
            dark: RGBA(r: 0.290196, g: 0.870588, b: 0.666667, a: 1.000000),
            highContrastLight: RGBA(r: 0.031373, g: 0.321569, b: 0.133333, a: 1.000000),
            highContrastDark: RGBA(r: 0.447059, g: 0.941176, b: 0.760784, a: 1.000000)
        )
        public static let mermaidNoteBg = Token(
            name: "mermaidNoteBg",
            light: RGBA(r: 1.000000, g: 0.972549, b: 0.772549, a: 1.000000),
            dark: RGBA(r: 0.200000, g: 0.180392, b: 0.109804, a: 1.000000),
            highContrastLight: RGBA(r: 1.000000, g: 0.952941, b: 0.658824, a: 1.000000),
            highContrastDark: RGBA(r: 0.164706, g: 0.141176, b: 0.054902, a: 1.000000)
        )
        public static let mermaidGanttBg = Token(
            name: "mermaidGanttBg",
            light: RGBA(r: 0.964706, g: 0.972549, b: 0.980392, a: 1.000000),
            dark: RGBA(r: 0.125490, g: 0.125490, b: 0.141176, a: 1.000000),
            highContrastLight: RGBA(r: 0.956863, g: 0.964706, b: 0.972549, a: 1.000000),
            highContrastDark: RGBA(r: 0.070588, g: 0.070588, b: 0.086275, a: 1.000000)
        )
        public static let mermaidGanttDone = Token(
            name: "mermaidGanttDone",
            light: RGBA(r: 0.066667, g: 0.419608, b: 0.188235, a: 1.000000),
            dark: RGBA(r: 0.290196, g: 0.870588, b: 0.666667, a: 1.000000),
            highContrastLight: RGBA(r: 0.031373, g: 0.321569, b: 0.133333, a: 1.000000),
            highContrastDark: RGBA(r: 0.447059, g: 0.941176, b: 0.760784, a: 1.000000)
        )
        public static let mermaidGanttActive = Token(
            name: "mermaidGanttActive",
            light: RGBA(r: 0.035294, g: 0.341176, b: 0.764706, a: 1.000000),
            dark: RGBA(r: 0.376471, g: 0.772549, b: 1.000000, a: 1.000000),
            highContrastLight: RGBA(r: 0.000000, g: 0.239216, b: 0.600000, a: 1.000000),
            highContrastDark: RGBA(r: 0.560784, g: 0.815686, b: 1.000000, a: 1.000000)
        )
        public static let mermaidGanttCrit = Token(
            name: "mermaidGanttCrit",
            light: RGBA(r: 0.705882, g: 0.137255, b: 0.094118, a: 1.000000),
            dark: RGBA(r: 1.000000, g: 0.513725, b: 0.470588, a: 1.000000),
            highContrastLight: RGBA(r: 0.580392, g: 0.078431, b: 0.047059, a: 1.000000),
            highContrastDark: RGBA(r: 1.000000, g: 0.635294, b: 0.600000, a: 1.000000)
        )
    }

    public static let page: NSColor = Tokens.page.dynamicColor
    public static let text: NSColor = Tokens.text.dynamicColor
    public static let secondary: NSColor = Tokens.secondary.dynamicColor
    public static let quote: NSColor = Tokens.quote.dynamicColor
    public static let marker: NSColor = Tokens.marker.dynamicColor
    public static let code: NSColor = Tokens.code.dynamicColor
    public static let codeBackground: NSColor = Tokens.codeBackground.dynamicColor
    public static let inlineCodeBackground: NSColor = Tokens.inlineCodeBackground.dynamicColor
    public static let codeBorder: NSColor = Tokens.codeBorder.dynamicColor
    public static let link: NSColor = Tokens.link.dynamicColor
    public static let tag: NSColor = Tokens.tag.dynamicColor
    public static let tagBackground: NSColor = Tokens.tagBackground.dynamicColor
    public static let highlightBackground: NSColor = Tokens.highlightBackground.dynamicColor
    public static let highlightBorder: NSColor = Tokens.highlightBorder.dynamicColor
    public static let tableHeaderBackground: NSColor = Tokens.tableHeaderBackground.dynamicColor
    public static let tableStripeBackground: NSColor = Tokens.tableStripeBackground.dynamicColor
    public static let tableBorder: NSColor = Tokens.tableBorder.dynamicColor
    public static let controlBackground: NSColor = Tokens.controlBackground.dynamicColor
    public static let controlHighlight: NSColor = Tokens.controlHighlight.dynamicColor
    public static let controlBorder: NSColor = Tokens.controlBorder.dynamicColor
    public static let rule: NSColor = Tokens.rule.dynamicColor
    public static let checkboxUncheckedBorder: NSColor = Tokens.checkboxUncheckedBorder.dynamicColor
    public static let htmlBadgeFill: NSColor = Tokens.htmlBadgeFill.dynamicColor
    public static let noteCardBackground: NSColor = Tokens.noteCardBackground.dynamicColor
    public static let noteCardBorder: NSColor = Tokens.noteCardBorder.dynamicColor
    public static let noteCardAccentBar: NSColor = Tokens.noteCardAccentBar.dynamicColor
    public static let noteCardHeading: NSColor = Tokens.noteCardHeading.dynamicColor
    public static let noteCardBody: NSColor = Tokens.noteCardBody.dynamicColor
    public static let syntaxKeyword: NSColor = Tokens.syntaxKeyword.dynamicColor
    public static let syntaxString: NSColor = Tokens.syntaxString.dynamicColor
    public static let syntaxNumber: NSColor = Tokens.syntaxNumber.dynamicColor
    public static let syntaxComment: NSColor = Tokens.syntaxComment.dynamicColor
    public static let syntaxFunction: NSColor = Tokens.syntaxFunction.dynamicColor
    public static let syntaxType: NSColor = Tokens.syntaxType.dynamicColor
    public static let syntaxConstant: NSColor = Tokens.syntaxConstant.dynamicColor
    public static let syntaxVariable: NSColor = Tokens.syntaxVariable.dynamicColor
    public static let syntaxOperator: NSColor = Tokens.syntaxOperator.dynamicColor
    public static let syntaxPunctuation: NSColor = Tokens.syntaxPunctuation.dynamicColor
    public static let syntaxAttribute: NSColor = Tokens.syntaxAttribute.dynamicColor
    public static let calloutBlue: NSColor = Tokens.calloutBlue.dynamicColor
    public static let calloutGreen: NSColor = Tokens.calloutGreen.dynamicColor
    public static let calloutPurple: NSColor = Tokens.calloutPurple.dynamicColor
    public static let calloutOrange: NSColor = Tokens.calloutOrange.dynamicColor
    public static let calloutRed: NSColor = Tokens.calloutRed.dynamicColor
    public static let calloutTeal: NSColor = Tokens.calloutTeal.dynamicColor
    public static let calloutYellow: NSColor = Tokens.calloutYellow.dynamicColor
    public static let calloutPink: NSColor = Tokens.calloutPink.dynamicColor
    public static let calloutIndigo: NSColor = Tokens.calloutIndigo.dynamicColor
    public static let calloutGray: NSColor = Tokens.calloutGray.dynamicColor
    public static let checkmarkLightInk: NSColor = Tokens.checkmarkLightInk.dynamicColor
    public static let checkmarkDarkInk: NSColor = Tokens.checkmarkDarkInk.dynamicColor
    public static let chromeOpaqueBorder: NSColor = Tokens.chromeOpaqueBorder.dynamicColor
    public static let chromeMaterialBorder: NSColor = Tokens.chromeMaterialBorder.dynamicColor
    public static let mermaidCanvas: NSColor = Tokens.mermaidCanvas.dynamicColor
    public static let mermaidNodeBg: NSColor = Tokens.mermaidNodeBg.dynamicColor
    public static let mermaidNodeStroke: NSColor = Tokens.mermaidNodeStroke.dynamicColor
    public static let mermaidAccentStroke: NSColor = Tokens.mermaidAccentStroke.dynamicColor
    public static let mermaidMutedStroke: NSColor = Tokens.mermaidMutedStroke.dynamicColor
    public static let mermaidBorder: NSColor = Tokens.mermaidBorder.dynamicColor
    public static let mermaidSubtle: NSColor = Tokens.mermaidSubtle.dynamicColor
    public static let mermaidText: NSColor = Tokens.mermaidText.dynamicColor
    public static let mermaidMuted: NSColor = Tokens.mermaidMuted.dynamicColor
    public static let mermaidEdge: NSColor = Tokens.mermaidEdge.dynamicColor
    public static let mermaidEdgeAccent: NSColor = Tokens.mermaidEdgeAccent.dynamicColor
    public static let mermaidNoteBg: NSColor = Tokens.mermaidNoteBg.dynamicColor
    public static let mermaidGanttBg: NSColor = Tokens.mermaidGanttBg.dynamicColor
    public static let mermaidGanttDone: NSColor = Tokens.mermaidGanttDone.dynamicColor
    public static let mermaidGanttActive: NSColor = Tokens.mermaidGanttActive.dynamicColor
    public static let mermaidGanttCrit: NSColor = Tokens.mermaidGanttCrit.dynamicColor

    /// Computes WCAG 2.2 relative luminance for a resolved sRGB color.
    public static func relativeLuminance(of color: NSColor) -> Double {
        guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ c: CGFloat) -> Double {
            let v = Double(min(max(c, 0), 1))
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(srgb.redComponent)
            + 0.7152 * linear(srgb.greenComponent)
            + 0.0722 * linear(srgb.blueComponent)
    }

    /// Picks whichever checkmark ink (light or dark) yields higher WCAG 2.2
    /// contrast against `accent` resolved in the active appearance.
    public static func checkmarkColor(for accent: NSColor) -> NSColor {
        NSColor(name: NSColor.Name("MarkDev.checkmarkAdaptive")) { appearance in
            let mode = Appearance(nsAppearance: appearance)
            let lightInk = Tokens.checkmarkLightInk.color(for: mode)
            let darkInk = Tokens.checkmarkDarkInk.color(for: mode)
            var resolvedAccent = accent
            appearance.performAsCurrentDrawingAppearance {
                if let srgb = accent.usingColorSpace(.sRGB) {
                    resolvedAccent = srgb
                }
            }
            let accentLum = relativeLuminance(of: resolvedAccent)
            let lightLum = relativeLuminance(of: lightInk)
            let darkLum = relativeLuminance(of: darkInk)
            let lightRatio = (max(lightLum, accentLum) + 0.05) / (min(lightLum, accentLum) + 0.05)
            let darkRatio = (max(darkLum, accentLum) + 0.05) / (min(darkLum, accentLum) + 0.05)
            return lightRatio >= darkRatio ? lightInk : darkInk
        }
    }
}
