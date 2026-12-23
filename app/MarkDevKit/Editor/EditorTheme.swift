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
    public var accentColor: NSColor {
        didSet { accentTextColor = EditorInk.readable(accentColor) }
    }
    /// The accent as *text* (wikilinks, footnote marks, formula source): the
    /// accent itself where it reads, otherwise the nearest shade that does.
    /// ``accentColor`` stays for fills and the caret. Stored, so every run
    /// styled from one theme shares one colour object and compares equal.
    public private(set) var accentTextColor: NSColor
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
        textColor: SemanticPalette.text,
        secondaryColor: SemanticPalette.secondary,
        accentColor: .controlAccentColor,
        codeColor: SemanticPalette.code,
        codeBackground: SemanticPalette.codeBackground,
        linkColor: SemanticPalette.link,
        tagColor: SemanticPalette.tag,
        highlightBackground: SemanticPalette.highlightBackground,
        quoteColor: SemanticPalette.quote,
        markerColor: SemanticPalette.marker
    )

    public static let serif = EditorTheme(
        bodyFont: NSFont(name: "Georgia", size: 16) ?? .systemFont(ofSize: 16),
        monoFont: .monospacedSystemFont(ofSize: 13.5, weight: .regular),
        headingScale: [1.9, 1.55, 1.3, 1.15, 1.05, 1.0],
        lineSpacing: 6,
        paragraphSpacing: 14,
        contentWidth: 720,
        insets: NSSize(width: 32, height: 28),
        textColor: SemanticPalette.text,
        secondaryColor: SemanticPalette.secondary,
        accentColor: .controlAccentColor,
        codeColor: SemanticPalette.code,
        codeBackground: SemanticPalette.codeBackground,
        linkColor: SemanticPalette.link,
        tagColor: SemanticPalette.tag,
        highlightBackground: SemanticPalette.highlightBackground,
        quoteColor: SemanticPalette.quote,
        markerColor: SemanticPalette.marker
    )

    public static let mono = EditorTheme(
        bodyFont: .monospacedSystemFont(ofSize: 14, weight: .regular),
        monoFont: .monospacedSystemFont(ofSize: 13.5, weight: .regular),
        headingScale: [1.6, 1.4, 1.25, 1.15, 1.05, 1.0],
        lineSpacing: 4,
        paragraphSpacing: 10,
        contentWidth: 780,
        insets: NSSize(width: 32, height: 28),
        textColor: SemanticPalette.text,
        secondaryColor: SemanticPalette.secondary,
        accentColor: .controlAccentColor,
        codeColor: SemanticPalette.code,
        codeBackground: SemanticPalette.codeBackground,
        linkColor: SemanticPalette.link,
        tagColor: SemanticPalette.tag,
        highlightBackground: SemanticPalette.highlightBackground,
        quoteColor: SemanticPalette.quote,
        markerColor: SemanticPalette.marker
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
        self.accentTextColor = EditorInk.readable(accentColor)
        self.codeColor = codeColor
        self.codeBackground = codeBackground
        self.linkColor = linkColor
        self.tagColor = tagColor
        self.highlightBackground = highlightBackground
        self.quoteColor = quoteColor
        self.markerColor = markerColor
    }

    /// macOS standard system body text size used as the 1.0x Dynamic Type baseline.
    public static let macOSBodyBaselinePointSize: CGFloat = 13

    /// Computes the Dynamic Type scale multiplier from `NSFont.preferredFont(forTextStyle: .body)`
    /// relative to the 13pt macOS body baseline, clamped to `0.6...3.0`.
    public static func dynamicTypeScale(
        preferredBodyPointSize: CGFloat = NSFont.preferredFont(forTextStyle: .body).pointSize
    ) -> CGFloat {
        guard preferredBodyPointSize.isFinite, preferredBodyPointSize > 0 else { return 1.0 }
        return min(max(preferredBodyPointSize / macOSBodyBaselinePointSize, 0.6), 3.0)
    }

    /// Returns a theme resolved with optional Dynamic Type scaling and explicit user `fontScale`,
    /// preserving preset font ratios and clamped to `0.6...3.0`.
    public func resolved(
        fontScale: CGFloat = 1.0,
        useDynamicType: Bool = true,
        preferredBodyPointSize: CGFloat = NSFont.preferredFont(forTextStyle: .body).pointSize
    ) -> EditorTheme {
        let userScale = fontScale.isFinite ? min(max(fontScale, 0.6), 3.0) : 1.0
        let dynamicScale = useDynamicType
            ? Self.dynamicTypeScale(preferredBodyPointSize: preferredBodyPointSize)
            : 1.0
        let combined = min(max(userScale * dynamicScale, 0.6), 3.0)
        return combined == 1.0 ? self : scaled(by: combined)
    }

    /// Compares unscaled typographic metrics so SwiftUI updates can detect genuine
    /// base-theme changes without being fooled by an active zoom scale.
    public func matchesBaseTypography(of other: EditorTheme) -> Bool {
        bodyFont == other.bodyFont
            && monoFont == other.monoFont
            && headingScale == other.headingScale
            && lineSpacing == other.lineSpacing
            && paragraphSpacing == other.paragraphSpacing
            && contentWidth == other.contentWidth
    }

    /// Returns a new theme with font sizes and line spacings scaled by `factor`.
    ///
    /// Scales compound: a theme already carrying the reader's font scale keeps
    /// it when a preview zooms further, and the two together stay inside
    /// ``EditorPreferences/fontScaleRange``.
    public func scaled(by factor: CGFloat) -> EditorTheme {
        let range = EditorPreferences.fontScaleRange
        let current = scaleFactor.isFinite && scaleFactor > 0 ? scaleFactor : 1.0
        let requested = factor.isFinite ? current * factor : current
        let combined = min(max(requested, range.lowerBound), range.upperBound)
        let clampedFactor = combined / current
        if abs(clampedFactor - 1.0) < 0.0001 {
            return self
        }
        let scaledBody = NSFont(descriptor: bodyFont.fontDescriptor, size: max((bodyFont.pointSize * clampedFactor).rounded(), 9)) ?? bodyFont
        let scaledMono = NSFont(descriptor: monoFont.fontDescriptor, size: max((monoFont.pointSize * clampedFactor).rounded(), 8)) ?? monoFont
        var copy = self
        copy.bodyFont = scaledBody
        copy.monoFont = scaledMono
        copy.lineSpacing = max(lineSpacing * clampedFactor, 1)
        copy.paragraphSpacing = max(paragraphSpacing * clampedFactor, 2)
        copy.scaleFactor = combined
        return copy
    }

    /// Resolves a typography preset with optional Dynamic Type sizing and user
    /// font scale (`0.6...3.0`) into one concrete `EditorTheme`.
    public static func resolved(
        preset: EditorPreferences.ThemePreset,
        fontScale: CGFloat = EditorPreferences.defaultFontScale,
        useDynamicType: Bool = EditorPreferences.defaultUseDynamicType,
        dynamicBodyPointSize: CGFloat? = nil
    ) -> EditorTheme {
        var base = preset.theme
        if useDynamicType {
            let preferredSize = max(
                dynamicBodyPointSize ?? NSFont.preferredFont(forTextStyle: .body).pointSize,
                9)
            let baselineBodySize = max(base.bodyFont.pointSize, 1)
            let ratio = preferredSize / baselineBodySize
            let dynamicBody = NSFont(descriptor: base.bodyFont.fontDescriptor, size: preferredSize) ?? base.bodyFont
            let dynamicMonoSize = max((base.monoFont.pointSize * ratio).rounded(), 8)
            let dynamicMono = NSFont(descriptor: base.monoFont.fontDescriptor, size: dynamicMonoSize) ?? base.monoFont
            base.bodyFont = dynamicBody
            base.monoFont = dynamicMono
            base.lineSpacing = max(base.lineSpacing * ratio, 1)
            base.paragraphSpacing = max(base.paragraphSpacing * ratio, 2)
        }
        return base.scaled(by: fontScale)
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
            switch SemanticPalette.Appearance(nsAppearance: appearance) {
            case .light: light
            case .dark: dark
            case .highContrastLight: highContrastLight ?? light
            case .highContrastDark: highContrastDark ?? dark
            }
        }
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

    /// Fill behind a run of inline code.
    ///
    /// Not ``codeBackground``: a fenced panel only ever lies on the page, while
    /// this pill also lies on table headers and callout tints. In dark mode the
    /// panel's white wash lifts those far enough to take the code ink under
    /// 4.5:1, so the pill is a grey that settles near one level instead.
    public var inlineCodeBackground: NSColor {
        SemanticPalette.inlineCodeBackground
    }

    /// Outline around a `==highlight==` pill. Dark mode only, where the fill has
    /// to be deep enough for every ink on it and so nearly matches an amber
    /// callout; elsewhere it is fully transparent and nothing is drawn.
    public var highlightBorder: NSColor {
        SemanticPalette.highlightBorder
    }

    /// Hairline around a code panel, so it reads as a card rather than a
    /// stretch of tinted paragraph.
    public var codeBorder: NSColor {
        SemanticPalette.codeBorder
    }

    /// Fill behind a table's header row.
    public var tableHeaderBackground: NSColor {
        SemanticPalette.tableHeaderBackground
    }

    /// Fill behind alternate body rows. Faint on purpose: banding should help
    /// the eye track across a wide row, not draw attention to itself.
    public var tableStripeBackground: NSColor {
        SemanticPalette.tableStripeBackground
    }

    /// The grid's own lines.
    public var tableBorder: NSColor {
        SemanticPalette.tableBorder
    }

    /// Fill behind a block's copy or zoom chip.
    ///
    /// Nearly opaque, unlike every other surface here, because this one is not
    /// always drawn on the page: a zoom chip sits on top of whatever the
    /// picture happens to be, and a 6% tint over a photograph is a control
    /// nobody can find.
    public var controlBackground: NSColor {
        SemanticPalette.controlBackground
    }

    /// The same chip under the pointer.
    public var controlHighlight: NSColor {
        SemanticPalette.controlHighlight
    }

    /// Hairline around a chip, so it keeps an edge on a background that
    /// happens to match its fill.
    public var controlBorder: NSColor {
        SemanticPalette.controlBorder
    }

    /// Stroke colour for thematic breaks (`---`), meeting WCAG 2.2 SC 1.4.11.
    public var ruleColor: NSColor {
        SemanticPalette.rule
    }

    /// Subtle fill behind an embedded note card.
    public var noteCardBackground: NSColor {
        SemanticPalette.noteCardBackground
    }

    /// Border around an embedded note card meeting WCAG 2.2 SC 1.4.11 (3:1).
    public var noteCardBorder: NSColor {
        SemanticPalette.noteCardBorder
    }

    /// Leading accent bar on an embedded note card meeting WCAG 2.2 SC 1.4.11 (3:1).
    public var noteCardAccent: NSColor {
        SemanticPalette.noteCardAccentBar
    }

    /// Stroke colour for unticked task checkboxes.
    public var checkboxUncheckedBorder: NSColor {
        SemanticPalette.checkboxUncheckedBorder
    }

    /// Fill behind an HTML flow remote-image badge chip.
    public var htmlBadgeFill: NSColor {
        SemanticPalette.htmlBadgeFill
    }

    /// Fill behind a `#tag` pill.
    public var tagBackground: NSColor {
        SemanticPalette.tagBackground
    }

    /// The tick inside a checked checkbox. Adapts to the resolved luminance of
    /// `accentColor` (keeping user-configured macOS accent hues dynamic while
    /// preserving legibility on bright accents such as Yellow).
    public var checkmarkColor: NSColor {
        Self.checkmarkColor(for: accentColor)
    }

    /// Returns a dynamic checkmark ink that selects light or dark ink from the
    /// manifest based on the resolved WCAG relative luminance of `accent`.
    public nonisolated static func checkmarkColor(for accent: NSColor) -> NSColor {
        SemanticPalette.checkmarkColor(for: accent)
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
