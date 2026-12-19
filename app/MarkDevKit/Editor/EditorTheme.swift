//
//  EditorTheme.swift
//  MarkDevKit
//
//  Typography and colour for the writing surface.
//

@preconcurrency import AppKit

/// Visual configuration for the editor.
///
/// The writing surface is deliberately *not* glass. Liquid Glass belongs to
/// the navigation layer floating above content; behind body text it costs
/// contrast and legibility for decoration. Chrome gets the glass, this gets
/// a flat, high-contrast background.
///
/// Colours are `NSColor` semantic or dynamic values so the same theme tracks
/// light and dark without a second definition.
@MainActor
public struct EditorTheme {
    // Typography
    public var bodyFont: NSFont
    public var monoFont: NSFont
    /// Multipliers for H1…H6.
    public var headingScale: [CGFloat]
    public var lineSpacing: CGFloat
    public var paragraphSpacing: CGFloat
    /// Reading measure. Long lines are the most common reason a Markdown
    /// editor is tiring to write in.
    public var contentWidth: CGFloat
    public var insets: NSSize
    /// Zoom scale applied to this theme (1.0 at 100%). Used to scale
    /// decoration fonts, checkboxes, and block controls in lockstep with text.
    public var scaleFactor: CGFloat

    // Colour
    public var textColor: NSColor
    public var secondaryColor: NSColor
    public var accentColor: NSColor
    public var codeColor: NSColor
    public var codeBackground: NSColor
    public var linkColor: NSColor
    public var tagColor: NSColor
    public var highlightBackground: NSColor
    public var quoteColor: NSColor
    /// Colour of revealed syntax markers, dimmed so they read as scaffolding
    /// rather than content.
    public var markerColor: NSColor

    public static let standard = EditorTheme(
        bodyFont: .systemFont(ofSize: 15),
        monoFont: .monospacedSystemFont(ofSize: 13.5, weight: .regular),
        headingScale: [1.9, 1.55, 1.3, 1.15, 1.05, 1.0],
        lineSpacing: 5,
        paragraphSpacing: 12,
        contentWidth: 720,
        insets: NSSize(width: 32, height: 28),
        textColor: .labelColor,
        secondaryColor: .secondaryLabelColor,
        accentColor: .controlAccentColor,
        codeColor: EditorTheme.defaultCodeColor,
        // Not derived from `quaternaryLabelColor`: that colour is already
        // heavily transparent, so tinting it again lands around 2% ink — a
        // panel too faint to read as a surface at all, which is most of why
        // code blocks looked like plain indented text.
        codeBackground: EditorTheme.defaultCodeBackground,
        linkColor: .linkColor,
        tagColor: EditorTheme.defaultTagColor,
        highlightBackground: NSColor.systemYellow.withAlphaComponent(0.28),
        quoteColor: .secondaryLabelColor,
        markerColor: EditorTheme.defaultMarkerColor
    )

    public static let serif = EditorTheme(
        bodyFont: NSFont(name: "Georgia", size: 16) ?? .systemFont(ofSize: 16),
        monoFont: .monospacedSystemFont(ofSize: 13.5, weight: .regular),
        headingScale: [1.9, 1.55, 1.3, 1.15, 1.05, 1.0],
        lineSpacing: 6,
        paragraphSpacing: 14,
        contentWidth: 720,
        insets: NSSize(width: 32, height: 28),
        textColor: .labelColor,
        secondaryColor: .secondaryLabelColor,
        accentColor: .controlAccentColor,
        codeColor: EditorTheme.defaultCodeColor,
        codeBackground: EditorTheme.defaultCodeBackground,
        linkColor: .linkColor,
        tagColor: EditorTheme.defaultTagColor,
        highlightBackground: NSColor.systemYellow.withAlphaComponent(0.28),
        quoteColor: .secondaryLabelColor,
        markerColor: EditorTheme.defaultMarkerColor
    )

    public static let mono = EditorTheme(
        bodyFont: .monospacedSystemFont(ofSize: 14, weight: .regular),
        monoFont: .monospacedSystemFont(ofSize: 13.5, weight: .regular),
        headingScale: [1.6, 1.4, 1.25, 1.15, 1.05, 1.0],
        lineSpacing: 4,
        paragraphSpacing: 10,
        contentWidth: 780,
        insets: NSSize(width: 32, height: 28),
        textColor: .labelColor,
        secondaryColor: .secondaryLabelColor,
        accentColor: .controlAccentColor,
        codeColor: EditorTheme.defaultCodeColor,
        codeBackground: EditorTheme.defaultCodeBackground,
        linkColor: .linkColor,
        tagColor: EditorTheme.defaultTagColor,
        highlightBackground: NSColor.systemYellow.withAlphaComponent(0.28),
        quoteColor: .secondaryLabelColor,
        markerColor: EditorTheme.defaultMarkerColor
    )

    public init(
        bodyFont: NSFont,
        monoFont: NSFont,
        headingScale: [CGFloat],
        lineSpacing: CGFloat,
        paragraphSpacing: CGFloat,
        contentWidth: CGFloat,
        insets: NSSize,
        scaleFactor: CGFloat = 1.0,
        textColor: NSColor,
        secondaryColor: NSColor,
        accentColor: NSColor,
        codeColor: NSColor,
        codeBackground: NSColor,
        linkColor: NSColor,
        tagColor: NSColor,
        highlightBackground: NSColor,
        quoteColor: NSColor,
        markerColor: NSColor
    ) {
        self.bodyFont = bodyFont
        self.monoFont = monoFont
        self.headingScale = headingScale
        self.lineSpacing = lineSpacing
        self.paragraphSpacing = paragraphSpacing
        self.contentWidth = contentWidth
        self.insets = insets
        self.scaleFactor = scaleFactor
        self.textColor = textColor
        self.secondaryColor = secondaryColor
        self.accentColor = accentColor
        self.codeColor = codeColor
        self.codeBackground = codeBackground
        self.linkColor = linkColor
        self.tagColor = tagColor
        self.highlightBackground = highlightBackground
        self.quoteColor = quoteColor
        self.markerColor = markerColor
    }

    /// Returns a new theme with font sizes and line spacings scaled by `factor`.
    public func scaled(by factor: CGFloat) -> EditorTheme {
        let clampedFactor = min(max(factor, 0.6), 3.0)
        let scaledBody = NSFont(descriptor: bodyFont.fontDescriptor, size: max((bodyFont.pointSize * clampedFactor).rounded(), 9)) ?? bodyFont
        let scaledMono = NSFont(descriptor: monoFont.fontDescriptor, size: max((monoFont.pointSize * clampedFactor).rounded(), 8)) ?? monoFont
        var copy = self
        copy.bodyFont = scaledBody
        copy.monoFont = scaledMono
        copy.lineSpacing = max(lineSpacing * clampedFactor, 1)
        copy.paragraphSpacing = max(paragraphSpacing * clampedFactor, 2)
        copy.scaleFactor = clampedFactor
        return copy
    }

    /// Bold heading font for `level` (1–6).
    public func headingFont(level: Int) -> NSFont {
        let index = min(max(level, 1), headingScale.count) - 1
        let size = bodyFont.pointSize * headingScale[index]
        let desc = bodyFont.fontDescriptor.withSymbolicTraits(.bold)
        return NSFont(descriptor: desc, size: size) ?? .boldSystemFont(ofSize: size)
    }

    // MARK: - Derived surfaces
    //
    // Derived rather than stored: a code panel's border is not an independent
    // design decision, it is "the code background, one step firmer". Storing
    // each one would let a theme set a border that no longer belongs to its
    // own background, and would make every call site of the initialiser churn
    // whenever the renderer learns to draw one more thing.

    /// A colour that resolves differently in light and dark appearance,
    /// and adapts when Increase Contrast is active in system Accessibility settings.
    ///
    /// The semantic `NSColor` statics are the right default for *text*, but
    /// the decoration surfaces need known ink levels: composing an alpha onto
    /// an already-translucent semantic colour multiplies the two, and the
    /// result is a panel nobody can see.
    nonisolated static func adaptive(
        _ name: String,
        light: NSColor,
        dark: NSColor,
        highContrastLight: NSColor? = nil,
        highContrastDark: NSColor? = nil
    ) -> NSColor {
        NSColor(name: NSColor.Name(name)) { appearance in
            // Resolve from the view's appearance rather than the process-wide
            // NSWorkspace singleton. Besides being correct for a window whose
            // appearance differs from the system, this API is extension-safe.
            let match = appearance.bestMatch(from: [
                .accessibilityHighContrastAqua,
                .accessibilityHighContrastDarkAqua,
                .aqua,
                .darkAqua,
            ])
            let isDark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let isHighContrast = match == .accessibilityHighContrastAqua
                || match == .accessibilityHighContrastDarkAqua
            if isHighContrast {
                if isDark, let hc = highContrastDark { return hc }
                if !isDark, let hc = highContrastLight { return hc }
            }
            return isDark ? dark : light
        }
    }

    private nonisolated static var defaultCodeBackground: NSColor {
        adaptive(
            "codeSurface",
            light: NSColor(white: 0, alpha: 0.045),
            dark: NSColor(white: 1, alpha: 0.075),
            highContrastLight: NSColor(white: 0, alpha: 0.06),
            highContrastDark: NSColor(white: 1, alpha: 0.09))
    }

    private nonisolated static var defaultCodeColor: NSColor {
        adaptive(
            "codeInk",
            light: NSColor(srgbRed: 0.690, green: 0.063, blue: 0.314, alpha: 1),
            dark: NSColor(srgbRed: 1.000, green: 0.420, blue: 0.576, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.541, green: 0.043, blue: 0.243, alpha: 1),
            highContrastDark: NSColor(srgbRed: 1.000, green: 0.561, blue: 0.690, alpha: 1))
    }

    private nonisolated static var defaultTagColor: NSColor {
        adaptive(
            "tagInk",
            light: NSColor(srgbRed: 0.039, green: 0.400, blue: 0.439, alpha: 1),
            dark: NSColor(srgbRed: 0.298, green: 0.831, blue: 0.910, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.024, green: 0.302, blue: 0.329, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.486, green: 0.910, blue: 0.973, alpha: 1))
    }

    private nonisolated static var defaultMarkerColor: NSColor {
        adaptive(
            "markerInk",
            light: NSColor(srgbRed: 0.349, green: 0.349, blue: 0.349, alpha: 1),
            dark: NSColor(srgbRed: 0.651, green: 0.651, blue: 0.682, alpha: 1),
            highContrastLight: NSColor(srgbRed: 0.220, green: 0.220, blue: 0.220, alpha: 1),
            highContrastDark: NSColor(srgbRed: 0.816, green: 0.816, blue: 0.847, alpha: 1))
    }

    /// Leading between the lines of a code block.
    ///
    /// Tighter than prose, and derived rather than stored for the same reason
    /// the surfaces below are: it is not an independent decision but "prose
    /// leading, closed up". A listing is read as one object, and giving it
    /// body leading makes a five-line fence as tall as a paragraph.
    public var codeLineSpacing: CGFloat {
        (lineSpacing * 0.4).rounded()
    }

    /// Hairline around a code panel, so it reads as a card rather than a
    /// stretch of tinted paragraph.
    public var codeBorder: NSColor {
        Self.adaptive(
            "codeBorder",
            light: NSColor(white: 0, alpha: 0.45),
            dark: NSColor(white: 1, alpha: 0.44),
            highContrastLight: NSColor(white: 0, alpha: 0.72),
            highContrastDark: NSColor(white: 1, alpha: 0.72))
    }

    /// Fill behind a table's header row.
    public var tableHeaderBackground: NSColor {
        Self.adaptive(
            "tableHeader",
            light: NSColor(white: 0, alpha: 0.065),
            dark: NSColor(white: 1, alpha: 0.10),
            highContrastLight: NSColor(white: 0, alpha: 0.22),
            highContrastDark: NSColor(white: 1, alpha: 0.28))
    }

    /// Fill behind alternate body rows. Faint on purpose: banding should help
    /// the eye track across a wide row, not draw attention to itself.
    public var tableStripeBackground: NSColor {
        Self.adaptive(
            "tableStripe",
            light: NSColor(white: 0, alpha: 0.028),
            dark: NSColor(white: 1, alpha: 0.05),
            highContrastLight: NSColor(white: 0, alpha: 0.12),
            highContrastDark: NSColor(white: 1, alpha: 0.16))
    }

    /// The grid's own lines.
    public var tableBorder: NSColor {
        Self.adaptive(
            "tableBorder",
            light: NSColor(white: 0, alpha: 0.45),
            dark: NSColor(white: 1, alpha: 0.44),
            highContrastLight: NSColor(white: 0, alpha: 0.72),
            highContrastDark: NSColor(white: 1, alpha: 0.72))
    }

    /// Thematic break (`---`) stroke meeting WCAG 2.2 SC 1.4.11 (3:1).
    public var ruleColor: NSColor {
        Self.adaptive(
            "thematicRule",
            light: NSColor(white: 0, alpha: 0.44),
            dark: NSColor(white: 1, alpha: 0.42),
            highContrastLight: NSColor(white: 0, alpha: 0.70),
            highContrastDark: NSColor(white: 1, alpha: 0.70))
    }

    /// Subtle fill behind an embedded note card.
    public var noteCardBackground: NSColor {
        Self.adaptive(
            "noteCardSurface",
            light: NSColor(white: 0, alpha: 0.05),
            dark: NSColor(white: 1, alpha: 0.07),
            highContrastLight: NSColor(white: 0, alpha: 0.07),
            highContrastDark: NSColor(white: 1, alpha: 0.10))
    }

    /// Border around an embedded note card meeting WCAG 2.2 SC 1.4.11 (3:1).
    public var noteCardBorder: NSColor {
        Self.adaptive(
            "noteCardBorder",
            light: NSColor(white: 0, alpha: 0.45),
            dark: NSColor(white: 1, alpha: 0.44),
            highContrastLight: NSColor(white: 0, alpha: 0.72),
            highContrastDark: NSColor(white: 1, alpha: 0.72))
    }

    /// Leading accent bar on an embedded note card meeting WCAG 2.2 SC 1.4.11 (3:1).
    public var noteCardAccent: NSColor {
        Self.adaptive(
            "noteCardAccent",
            light: NSColor(white: 0, alpha: 0.52),
            dark: NSColor(white: 1, alpha: 0.52),
            highContrastLight: NSColor(white: 0, alpha: 0.80),
            highContrastDark: NSColor(white: 1, alpha: 0.80))
    }

    /// Fill behind a block's copy or zoom chip.
    ///
    /// Nearly opaque, unlike every other surface here, because this one is not
    /// always drawn on the page: a zoom chip sits on top of whatever the
    /// picture happens to be, and a 6% tint over a photograph is a control
    /// nobody can find.
    public var controlBackground: NSColor {
        Self.adaptive(
            "controlChip",
            light: NSColor(white: 1, alpha: 0.86),
            dark: NSColor(white: 0.24, alpha: 0.9),
            highContrastLight: NSColor(white: 1, alpha: 0.96),
            highContrastDark: NSColor(white: 0.20, alpha: 0.96))
    }

    /// The same chip under the pointer.
    public var controlHighlight: NSColor {
        Self.adaptive(
            "controlChipHover",
            light: NSColor(white: 1, alpha: 1),
            dark: NSColor(white: 0.34, alpha: 1))
    }

    /// Hairline around a chip, so it keeps an edge on a background that
    /// happens to match its fill.
    public var controlBorder: NSColor {
        Self.adaptive(
            "controlChipBorder",
            light: NSColor(white: 0, alpha: 0.46),
            dark: NSColor(white: 1, alpha: 0.48),
            highContrastLight: NSColor(white: 0, alpha: 0.75),
            highContrastDark: NSColor(white: 1, alpha: 0.75))
    }

    /// Fill behind a `#tag` pill.
    public var tagBackground: NSColor {
        tagColor.withAlphaComponent(0.16)
    }

    /// The tick inside a checked checkbox, and the ink of custom task status
    /// glyphs drawn on the accent. Picks whichever of black or white contrasts
    /// more with the resolved `accentColor`, which keeps the glyph at or above
    /// 4.5:1 for every accent: a fixed luminance cut-off above the crossover
    /// (about 0.179) left mid-luminance accents such as the default blue on
    /// white ink at roughly 4:1.
    public var checkmarkColor: NSColor {
        let accent = accentColor
        return NSColor(name: NSColor.Name("checkmarkInk")) { appearance in
            var resolved = accent
            appearance.performAsCurrentDrawingAppearance {
                if let srgb = accent.usingColorSpace(.sRGB) {
                    resolved = srgb
                }
            }
            func linear(_ channel: CGFloat) -> Double {
                let v = Double(min(max(channel, 0), 1))
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            let luminance =
                0.2126 * linear(resolved.redComponent)
                + 0.7152 * linear(resolved.greenComponent)
                + 0.0722 * linear(resolved.blueComponent)
            let contrastWithWhite = 1.05 / (luminance + 0.05)
            let contrastWithBlack = (luminance + 0.05) / 0.05
            return contrastWithBlack > contrastWithWhite ? .black : .white
        }
    }

    /// Point size that collapses a syntax marker to visually nothing.
    ///
    /// Not zero: a zero-size font produces degenerate metrics in layout.
    /// This is small enough to be invisible while remaining a real glyph, so
    /// the characters stay in text storage where selection, copy, and undo
    /// still see them.
    public static let hiddenMarkerFontSize: CGFloat = 0.01

    /// The font used for collapsed markers.
    public var hiddenMarkerFont: NSFont {
        .systemFont(ofSize: Self.hiddenMarkerFontSize)
    }
}
