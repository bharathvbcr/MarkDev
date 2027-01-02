//
//  GlassTheme.swift
//  MarkDevKit
//
//  Design tokens and glass surfaces for the navigation layer.
//

import AppKit
import SwiftUI

/// Shared spacing, radii, and motion for MarkDev's chrome.
///
/// # Where glass belongs
///
/// Apple's guidance is that Liquid Glass is the *navigation layer floating
/// above content*. MarkDev follows that literally: the sidebar, tab strip,
/// toolbar, inspector, and palette are glass; the writing surface never is.
/// Glass behind body text trades legibility for decoration, and a Markdown
/// editor is a reading tool first.
public enum GlassTheme {
    // MARK: Metrics

    public enum Spacing {
        public static let hairline: CGFloat = 2
        public static let tight: CGFloat = 6
        public static let snug: CGFloat = 10
        public static let regular: CGFloat = 14
        public static let loose: CGFloat = 20
    }

    public enum Radius {
        public static let small: CGFloat = 8
        public static let medium: CGFloat = 12
        public static let large: CGFloat = 18
    }

    /// Width of a divider's grab area.
    ///
    /// The visible line is 1pt, but a 1pt target is unhittable. Ten points is
    /// the smallest band that stays comfortable without the cursor flickering
    /// between panes.
    public static let dividerHitWidth: CGFloat = 10
    public static let dividerLineWidth: CGFloat = 1
    /// Thickness the line grows to under the pointer or during a drag.
    public static let dividerActiveLineWidth: CGFloat = 3
    /// The grip that appears at the seam's midpoint while it is active.
    public static let dividerGripLength: CGFloat = 26
    public static let dividerGripThickness: CGFloat = 5

    /// Width rules for the navigator, on the leading edge.
    public static let sidebar = PanelSizeRange(preferred: 260, minimum: 180, maximum: 420)
    /// Width rules for the inspector, on the trailing edge. Wider than the
    /// navigator because backlink context is prose, and prose in a 180pt
    /// column wraps into an unreadable ribbon.
    public static let inspector = PanelSizeRange(preferred: 300, minimum: 220, maximum: 460)

    /// Compact prose width used by the live window-geometry model. The former
    /// fixed minimum reserved two editors plus both panels in every window,
    /// making a one-pane window wider than many laptop work areas.
    public static let minimumEditorPaneWidth: CGFloat = 260

    /// Height rules for the terminal drawer, along the bottom edge.
    ///
    /// The minimum is deliberately generous: a shell shorter than about ten
    /// rows cannot show a compiler error or a CLI's progress output without
    /// scrolling it away, which makes the drawer worse than no drawer.
    public static let terminal = PanelSizeRange(preferred: 260, minimum: 160, maximum: 720)

    /// Height of the status readout under each pane.
    public static let statusBarHeight: CGFloat = 26

    // MARK: Motion

    /// Standard spring for chrome that moves.
    public static let spring = Animation.spring(response: 0.34, dampingFraction: 0.82)
    /// Quicker spring for small, frequent transitions.
    public static let quickSpring = Animation.spring(response: 0.22, dampingFraction: 0.86)

    /// Returns `animation` unless the viewer has asked for reduced motion.
    ///
    /// A glass interface leans on movement to explain itself, which is
    /// exactly why it has to stop when someone turns motion off — for
    /// vestibular sensitivity this is not a preference but a usability floor.
    public static func motion(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }

    // MARK: Semantic Status

    /// Semantic status tones backed by WCAG 2.2 AA verified tokens in ``SemanticPalette``.
    ///
    /// Use these helpers instead of raw SwiftUI or AppKit system status colors
    /// so banners, inline replace diffs, warning icons, and diagnostic captions
    /// track Light, Dark, and macOS Increase Contrast appearances reliably.
    public enum StatusTone: CaseIterable, Sendable, Hashable {
        case error
        case warning
        case success
        case caution

        /// Dynamic AppKit color token from ``SemanticPalette``.
        public var nsColor: NSColor {
            switch self {
            case .error: SemanticPalette.statusError
            case .warning: SemanticPalette.statusWarning
            case .success: SemanticPalette.statusSuccess
            case .caution: SemanticPalette.statusCaution
            }
        }

        /// Underlying ``SemanticPalette/Token`` for appearance-specific inspection and testing.
        public var token: SemanticPalette.Token {
            switch self {
            case .error: SemanticPalette.Tokens.statusError
            case .warning: SemanticPalette.Tokens.statusWarning
            case .success: SemanticPalette.Tokens.statusSuccess
            case .caution: SemanticPalette.Tokens.statusCaution
            }
        }

        /// Foreground ink for status text, icons, and underlines.
        public var foreground: Color {
            Color(nsColor: nsColor)
        }

        /// Soft tinted surface fill calibrated to preserve 4.5:1 foreground contrast.
        public var fill: Color {
            fill(opacity: Double(SemanticPalette.statusFillAlpha))
        }

        /// Tinted surface fill with a caller-specified opacity.
        public func fill(opacity: Double) -> Color {
            foreground.opacity(opacity)
        }

        /// Subtle border stroke harmonizing with ``foreground`` and ``fill``.
        public var border: Color {
            border(opacity: 0.32)
        }

        /// Border stroke with a caller-specified opacity.
        public func border(opacity: Double) -> Color {
            foreground.opacity(opacity)
        }
    }
}

/// Minimum window geometry derived from the workspace that is actually live.
///
/// Horizontal splits consume additional width; vertical splits do not. Side
/// panels contribute only while visible and use their compact minima rather
/// than forcing preferred widths. The host may cap the result to its screen's
/// visible frame, where the compact toolbar keeps every command reachable.
public struct WorkspaceWindowGeometry: Equatable, Sendable {
    public static let absoluteMinimumWidth: CGFloat = 360
    public static let minimumHeight: CGFloat = 480

    public let paneCount: Int
    public let horizontalPaneCount: Int
    public let showsSidebar: Bool
    public let showsInspector: Bool

    public init(
        layout: SplitLayout,
        showsSidebar: Bool,
        showsInspector: Bool
    ) {
        paneCount = max(1, layout.paneCount)
        horizontalPaneCount = min(
            paneCount,
            max(1, Self.horizontalPaneCount(in: layout.root)))
        self.showsSidebar = showsSidebar
        self.showsInspector = showsInspector
    }

    /// Desired minimum before the host screen's usable width is known.
    public var desiredMinimumWidth: CGFloat {
        let panels = (showsSidebar ? GlassTheme.sidebar.minimum : 0)
            + (showsInspector ? GlassTheme.inspector.minimum : 0)
        let dividerCount = max(0, horizontalPaneCount - 1)
            + (showsSidebar ? 1 : 0)
            + (showsInspector ? 1 : 0)
        let editors = CGFloat(horizontalPaneCount) * GlassTheme.minimumEditorPaneWidth
        return max(
            Self.absoluteMinimumWidth,
            panels + editors + CGFloat(dividerCount) * GlassTheme.dividerHitWidth)
    }

    /// The content minimum installed on a real window.
    ///
    /// An unavailable or non-finite work area leaves the desired result
    /// untouched. A real narrow screen wins over it so the title bar and
    /// compact toolbar cannot be pushed beyond the visible desktop.
    public func minimumWidth(maximumAvailableWidth: CGFloat?) -> CGFloat {
        guard let maximumAvailableWidth,
            maximumAvailableWidth.isFinite,
            maximumAvailableWidth > 0
        else { return desiredMinimumWidth }
        return min(desiredMinimumWidth, maximumAvailableWidth)
    }

    private static func horizontalPaneCount(in node: SplitNode) -> Int {
        switch node {
        case .leaf:
            return 1
        case .split(let group):
            let childWidths = group.children.map { horizontalPaneCount(in: $0) }
            switch group.axis {
            case .horizontal:
                return childWidths.reduce(0, +)
            case .vertical:
                return childWidths.max() ?? 1
            }
        }
    }
}

/// The sizes a panel may take along its resizable axis, and the size it
/// returns to.
///
/// Named for size rather than width because the same rules govern the terminal
/// drawer's *height*: the axis is the caller's business, the clamping is not.
///
/// A pure value for the same reason ``SplitLayout`` is one: "a panel can never
/// be dragged shut" is then a tested property of the model rather than a clamp
/// copied into every view that draws a drag handle.
public struct PanelSizeRange: Sendable, Equatable {
    /// The size a fresh window opens at, and that a double-click restores.
    public let preferred: CGFloat
    public let minimum: CGFloat
    public let maximum: CGFloat

    public init(preferred: CGFloat, minimum: CGFloat, maximum: CGFloat) {
        precondition(
            minimum <= preferred && preferred <= maximum,
            "A panel's preferred size must lie inside its own range.")
        self.preferred = preferred
        self.minimum = minimum
        self.maximum = maximum
    }

    /// `size` brought inside the range.
    ///
    /// A non-finite size falls back to ``preferred``. Drag arithmetic divides
    /// by container sizes that are momentarily zero during window setup, and a
    /// NaN reaching `frame(width:)` corrupts the whole layout pass rather than
    /// failing where it was produced.
    public func clamping(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return preferred }
        return min(max(size, minimum), maximum)
    }
}

/// Applies a glass surface with MarkDev's standard shape and padding.
///
/// On macOS 26+, renders native Liquid Glass (`Glass.regular`) unless Reduce
/// Transparency is enabled. On macOS 15, falls back to standard SwiftUI
/// `.regularMaterial` (or an opaque `.windowBackgroundColor` fill when Reduce
/// Transparency is enabled) so every chrome surface stays legible.
public struct GlassPanel: ViewModifier {
    var radius: CGFloat
    var tint: Color?
    var interactive: Bool
    var padding: EdgeInsets

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @available(macOS 26.0, *)
    private var glassStyle: Glass {
        var glass = Glass.regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }

    @ViewBuilder
    public func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .padding(padding)
                .background(
                    RoundedRectangle(cornerRadius: radius)
                        .fill(Color(nsColor: .windowBackgroundColor))
                )
        } else if #available(macOS 26.0, *) {
            content
                .padding(padding)
                .glassEffect(glassStyle, in: .rect(cornerRadius: radius))
        } else {
            content
                .padding(padding)
                .background(
                    RoundedRectangle(cornerRadius: radius)
                        .fill(.regularMaterial)
                )
                .overlay {
                    if let tint {
                        RoundedRectangle(cornerRadius: radius)
                            .fill(tint)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: radius)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        .allowsHitTesting(false)
                )
        }
    }
}

/// Groups neighboring Liquid Glass chrome controls on macOS 26+, and passes
/// content through directly on macOS 15.
public struct GlassChromeContainer<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    @ViewBuilder
    public var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

/// Applies Liquid Glass to an arbitrary chrome shape on macOS 26+ unless
/// Reduce Transparency is enabled, and a standard SwiftUI material (or opaque
/// fallback under Reduce Transparency) on macOS 15.
private struct GlassChromeSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @available(macOS 26.0, *)
    private var glassStyle: Glass {
        var glass = Glass.regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                )
                .overlay {
                    if let tint {
                        shape.fill(tint).allowsHitTesting(false)
                    }
                }
                .overlay(
                    shape
                        .strokeBorder(Color(nsColor: SemanticPalette.chromeOpaqueBorder), lineWidth: 0.5)
                        .allowsHitTesting(false)
                )
        } else if #available(macOS 26.0, *) {
            content.glassEffect(glassStyle, in: shape)
        } else {
            content
                .background(
                    shape.fill(.regularMaterial)
                )
                .overlay {
                    if let tint {
                        shape.fill(tint).allowsHitTesting(false)
                    }
                }
                .overlay(
                    shape
                        .strokeBorder(Color(nsColor: SemanticPalette.chromeMaterialBorder), lineWidth: 0.5)
                        .allowsHitTesting(false)
                )
        }
    }
}

extension View {
    /// Applies a Liquid Glass surface on macOS 26+ and a standard SwiftUI
    /// material fallback on macOS 15 while preserving hit-target geometry.
    public func glassChromeSurface<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(GlassChromeSurfaceModifier(shape: shape, tint: tint, interactive: interactive))
    }

    /// Associates a chrome control with a Liquid Glass morphing namespace on
    /// macOS 26+, and is a no-op on macOS 15.
    @ViewBuilder
    public func glassChromeID<ID: Hashable & Sendable>(
        _ id: ID, in namespace: Namespace.ID
    ) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }

    /// Extends content behind floating chrome on macOS 26+, and is a no-op on
    /// macOS 15.
    @ViewBuilder
    public func glassBackgroundExtension() -> some View {
        if #available(macOS 26.0, *) {
            self.backgroundExtensionEffect()
        } else {
            self
        }
    }
    /// Pads a control's content and claims the padded area as its hit target.
    ///
    /// **Apply this inside a `Button`'s (or `Menu`'s) label, never to the
    /// button itself.** Padding applied outside decides where a control
    /// *sits*, not where it *responds*: with `.buttonStyle(.plain)` the
    /// interactive region is the label's own shape, so
    ///
    /// ```swift
    /// Button { … } label: { Image(systemName: "sidebar.leading") }
    ///     .buttonStyle(.plain)
    ///     .padding(10)              // ← grows the glass, not the target
    ///     .glassEffect(.regular, in: .circle)
    /// ```
    ///
    /// draws a 36pt circle that only answers to the 15pt glyph at its centre.
    /// The ring around it looks exactly as pressable and does nothing, which
    /// reads as an app that intermittently ignores clicks. Padding inside the
    /// label, then naming the padded shape, makes the whole glass live.
    public func controlTarget<S: Shape>(_ shape: S, padding: EdgeInsets) -> some View {
        self.padding(padding).contentShape(shape)
    }

    /// ``controlTarget(_:padding:)`` with the same inset on every side.
    public func controlTarget<S: Shape>(
        _ shape: S, padding: CGFloat = GlassTheme.Spacing.snug
    ) -> some View {
        controlTarget(
            shape,
            padding: EdgeInsets(
                top: padding, leading: padding, bottom: padding, trailing: padding))
    }

    /// Wraps the view in a glass surface.
    ///
    /// Reserved for chrome. Applying it to the editor canvas is a bug, not a
    /// style choice — see ``GlassTheme``.
    public func glassPanel(
        radius: CGFloat = GlassTheme.Radius.medium,
        tint: Color? = nil,
        interactive: Bool = false,
        padding: EdgeInsets = EdgeInsets(
            top: GlassTheme.Spacing.snug,
            leading: GlassTheme.Spacing.regular,
            bottom: GlassTheme.Spacing.snug,
            trailing: GlassTheme.Spacing.regular)
    ) -> some View {
        modifier(
            GlassPanel(radius: radius, tint: tint, interactive: interactive, padding: padding))
    }

    /// Applies `animation` unless reduced motion is requested.
    public func glassMotion(_ animation: Animation = GlassTheme.spring, reduceMotion: Bool)
        -> some View
    {
        self.animation(GlassTheme.motion(animation, reduceMotion: reduceMotion), value: reduceMotion)
    }
}
