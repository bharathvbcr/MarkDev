//
//  MarkdownLayoutFragment.swift
//  MarkDevKit
//
//  Custom drawing behind code blocks, callouts, quotes, and rules.
//

@preconcurrency import AppKit
@preconcurrency import CoreText
import os

/// Immutable, concurrency-safe drawing values captured from `EditorTheme` on
/// the main actor. TextKit's fragment callbacks predate actor annotations and
/// may be nonisolated, so the renderer must not retain NSColor or NSFont.
struct BlockDecorationPalette: Sendable {
    let codeBackground: CGColor
    let inlineCodeFill: CGColor
    /// Hairline around a code panel, so it reads as a card.
    let codeBorder: CGColor
    let tableHeader: CGColor
    let tableBorder: CGColor
    let ruleColor: CGColor
    let quoteColor: CGColor
    let secondaryColor: CGColor
    let labelFont: CTFont
    /// Font for the explanation shown where content could not be rendered.
    /// Larger than ``labelFont``: this is a sentence the reader has to read and
    /// act on, not a word naming a block.
    let failureFont: CTFont
    /// Font for a drawn list bullet or number. Sized from the body font, so a
    /// bullet keeps its place beside the text at any type size.
    let listMarkerFont: CTFont
    /// Fill, hover fill, and edge of a block's copy or zoom chip.
    let controlBackground: CGColor
    let controlHighlight: CGColor
    let controlBorder: CGColor
    let checkboxUncheckedBorder: CGColor
    let accent: CGColor
    /// Contrasts with `accent`, for the tick inside a filled checkbox.
    let checkmark: CGColor
    /// One accent per ``CalloutKind``, indexed by raw value.
    let callouts: [CGColor]
    let highlightFill: CGColor
    /// Outline of a highlight, or `nil` where the fill stands out on its own.
    let highlightOutline: CGColor?
    let tagFill: CGColor
    /// Zoom scale factor captured from the theme (1.0 at 100%).
    let scale: CGFloat

    @MainActor
    init(theme: EditorTheme) {
        let zoom = BlockControlLayout.clampedScale(theme.scaleFactor)
        scale = zoom
        codeBackground = theme.codeBackground.cgColor
        inlineCodeFill = theme.inlineCodeBackground.cgColor
        codeBorder = theme.codeBorder.cgColor
        tableHeader = theme.tableHeaderBackground.cgColor
        tableBorder = theme.tableBorder.cgColor
        ruleColor = theme.ruleColor.cgColor
        quoteColor = theme.quoteColor.cgColor
        secondaryColor = theme.secondaryColor.cgColor
        let labelSize = max((9 * zoom).rounded(), 7)
        labelFont = CTFontCreateUIFontForLanguage(.smallSystem, labelSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, labelSize, nil)
        let failureSize = max((11 * zoom).rounded(), 8)
        failureFont = CTFontCreateUIFontForLanguage(.smallSystem, failureSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, failureSize, nil)
        listMarkerFont = CTFontCreateUIFontForLanguage(
            .system, theme.bodyFont.pointSize * 0.85, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, theme.bodyFont.pointSize * 0.85, nil)
        controlBackground = theme.controlBackground.cgColor
        controlHighlight = theme.controlHighlight.cgColor
        controlBorder = theme.controlBorder.cgColor
        checkboxUncheckedBorder = theme.checkboxUncheckedBorder.cgColor
        accent = theme.accentColor.cgColor
        checkmark = theme.checkmarkColor.cgColor
        callouts = CalloutKind.allCases.map { theme.calloutAccent($0).cgColor }
        highlightFill = theme.highlightBackground.cgColor
        let outline = theme.highlightBorder.cgColor
        highlightOutline = outline.alpha > 0 ? outline : nil
        tagFill = theme.tagBackground.cgColor
    }

    func calloutAccent(_ kind: CalloutKind) -> CGColor {
        let index = Int(kind.rawValue)
        return callouts.indices.contains(index) ? callouts[index] : callouts[0]
    }
}

/// One palette per text view, shared by all of its fragments, replaced whole.
///
/// The palette is a snapshot of fixed `CGColor`s — that part is right, because
/// a fragment may be asked to draw from anywhere. What must not happen is each
/// fragment holding its *own* copy: TextKit caches fragments against their
/// text element and reuses them across an appearance change, so a copy can
/// outlive the appearance it was resolved under, and no walk that hands out
/// replacements can be trusted to reach every survivor. Sharing one instance
/// and swapping its contents leaves nothing to go stale: every fragment,
/// on screen or not, reads the same value the moment it draws.
///
/// Reads are guarded by a lock rather than left to the main actor because
/// TextKit's fragment callbacks predate actor annotations; writes happen only
/// from the main actor (the view capturing a new palette).
final class BlockDecorationPaletteStore: @unchecked Sendable {
    private struct Snapshot {
        var palette: BlockDecorationPalette
        /// Bumped with every replacement. Fragments stamp this when their
        /// rendered content is resolved, so a bitmap drawn for a superseded
        /// generation knows to ask again before it draws. Starts at 1 so an
        /// unstamped fragment's 0 never looks current.
        var generation: Int = 1
    }

    private let lock: OSAllocatedUnfairLock<Snapshot>

    /// The standard palette touches AppKit colors and fonts, so construction
    /// belongs on the same actor as the text view that owns this store.
    @MainActor
    init() {
        lock = OSAllocatedUnfairLock(
            initialState: Snapshot(palette: BlockDecorationPalette(theme: .standard)))
    }

    /// The palette every fragment of one view should draw with right now.
    var current: BlockDecorationPalette {
        lock.withLock { $0.palette }
    }

    var generation: Int {
        lock.withLock { $0.generation }
    }

    /// Installs `palette` as the one answer for every fragment of the view.
    ///
    /// Main actor: callers are the view's theme and appearance hooks.
    @MainActor
    func replace(_ palette: BlockDecorationPalette) {
        lock.withLock { snapshot in
            snapshot.palette = palette
            snapshot.generation += 1
        }
    }
}

/// A narrow bridge for TextKit callbacks whose Objective-C declarations do
/// not carry AppKit's main-thread contract into Swift concurrency checking.
/// The fragment is unpacked only inside `MainActor.assumeIsolated`, whose
/// runtime precondition traps if TextKit ever violates that contract.
private struct MainActorFragmentReference: @unchecked Sendable {
    let fragment: MarkdownLayoutFragment
}

/// A layout fragment that paints block decoration behind its text.
///
/// This is the Apple-sanctioned extension point for custom block rendering in
/// TextKit 2: the layout manager's delegate returns a fragment subclass, and
/// the subclass overrides `draw(at:in:)`. TextKit 2 exposes no glyph layer, so
/// there is no other place to intervene.
///
/// Note the fragment draws decoration and then calls `super` for the text
/// itself. Painting the text here as well would mean reimplementing line
/// layout, which is precisely what TextKit already does correctly.
final class MarkdownLayoutFragment: NSTextLayoutFragment {
    var decoration: BlockDecoration = .none

    // MARK: - Accessibility

    func accessibilityLabel() -> String? {
        if let rendered = decoration.rendered {
            switch rendered.kind {
            case .math:
                return "Math formula: \(rendered.source)"
            case .diagram:
                return "Mermaid diagram: \(rendered.source)"
            case .image(let alt):
                return alt.isEmpty ? "Image: \(rendered.source)" : alt
            case .htmlFlow(let flow):
                let text = flow.plainText
                return text.isEmpty ? "HTML content" : text
            case .htmlComment:
                return nil
            case .noteEmbed(let title):
                return "Embedded note: \(title)"
            }
        }
        return nil
    }

    func accessibilityRole() -> NSAccessibility.Role? {
        switch decoration.rendered?.kind {
        case .htmlComment, nil:
            return nil
        case .htmlFlow(let flow):
            return flow.rows != nil ? .table : .group
        case .noteEmbed:
            return .group
        case .math, .diagram, .image:
            return .image
        }
    }

    /// The view whose palette store this fragment draws from.
    ///
    /// Weak, mirroring ``MarkdownTextView/controlFragments``: TextKit owns
    /// fragment lifetime, and nothing here may extend a view's. Set at
    /// creation by the delegate, which is also where every other
    /// view-derived answer is resolved.
    weak var textView: MarkdownTextView?

    /// The view's shared palette. One instance per text view, handed to every
    /// fragment at creation and replaced whole on an appearance change — see
    /// ``BlockDecorationPaletteStore``.
    var paletteStore: BlockDecorationPaletteStore?

    /// The palette this fragment draws with, read at draw time.
    ///
    /// Deliberately not a stored copy: a stored one survives the appearance
    /// it was resolved under on any fragment TextKit keeps alive, which is
    /// exactly how bullets ended up drawn in light ink on a dark page.
    private var palette: BlockDecorationPalette? { paletteStore?.current }

    /// Current zoom scale factor for decoration geometry.
    var decorationScale: CGFloat { palette?.scale ?? 1.0 }

    /// Content standing in for the block's text, resolved by the delegate.
    ///
    /// Rendering runs on the main actor — it typesets, lays out graphs, and
    /// reads files — while TextKit may call a fragment's metrics and drawing
    /// from anywhere. Resolving up front, like the palette does, keeps the
    /// fragment itself free of isolation concerns — with one gap: nothing
    /// re-runs it when the answer goes stale, because TextKit reuses this
    /// fragment object across an appearance change and never asks the
    /// delegate again. ``stampedGeneration`` and
    /// ``refreshRenderedContentIfStale(using:)`` close that gap.
    var renderedContent: RenderedContent?

    /// True while `renderedContent` is a size reservation and the bitmap is
    /// still being rasterised off the main actor.
    var renderPending = false

    /// Ticket of the raster this fragment is waiting on. A newer resolve
    /// replaces it, and the older completion then does nothing.
    var rasterTicket: UInt64 = 0

    /// Character range this fragment was built for, so a finished raster can
    /// invalidate that range and re-offer its zoom chip.
    var sourceCharacterRange: NSRange?

    /// A reserved band with no bitmap yet. Drawing paints a filled panel here
    /// so the wait is not an empty gap.
    var reservesPendingBand: Bool {
        renderPending && renderedContent?.cgImage == nil && (renderedContent?.size.height ?? 0) > 0
    }

    /// The ``BlockDecorationPaletteStore`` generation this fragment's rendered
    /// content was resolved under.
    ///
    /// A bitmap is rasterised for one appearance; the store's generation
    /// advances whenever the view recaptures its palette. A stamp behind the
    /// store means the bitmap was drawn for a superseded answer, and the
    /// fragment must ask again before painting it. Zero means never stamped —
    /// a state only a hand-built fragment can be in, and treated as stale.
    var stampedGeneration: Int = 0
    /// Width generation this fragment's table, frontmatter, or HTML flow layout
    /// was solved against. Stale off-screen fragments re-resolve lazily when
    /// scrolled into view or before draw.
    var stampedWidthGeneration: UInt64 = 0
    /// Why rendering failed, when it did.
    var renderFailure: RenderFailure?

    /// A word drawn in the block's top strip in place of the line of syntax
    /// that named it — a fence's language, an alert's flavour.
    ///
    /// Resolved by the delegate, like ``renderedContent``, because it depends
    /// on what is *collapsed* as well as on what was parsed: while the caret
    /// is inside the block its ```` ```bash ```` is on screen already, and a
    /// label beside it would be the same fact twice.
    var blockLabel: String?

    /// The glyph standing in for a collapsed list marker — a bullet, or the
    /// item's own number.
    ///
    /// A `- ` is *entirely* syntax: hiding it with nothing in its place turns
    /// a list into a stack of indented sentences, which is the failure
    /// ``RevealPolicy/markersRequiringReplacement`` exists to prevent.
    var listMarker: String?

    /// An Obsidian task status other than `x` — `/`, `-`, `>`, `?`, `!` —
    /// drawn in the checked box in place of the tick, so an in-progress or
    /// cancelled item is told apart from a done one.
    var taskStatus: Character?

    /// The drawn grid this fragment's table row belongs to, resolved by the
    /// delegate while the row's source is collapsed.
    ///
    /// `nil` whenever the row is showing its own Markdown — the caret is in
    /// the table, or the mode is `.source` — in which case TextKit lays the
    /// pipes out as ordinary text and this fragment adds nothing.
    var tableRow: TableRowLayout?

    /// The key/value panel standing in for collapsed frontmatter.
    var frontmatter: FrontmatterLayout?

    /// The laid-out GitHub-README HTML fragment this block draws.
    var htmlFlow: HTMLFlowLayout?

    /// Whether this fragment draws the chip that copies its block's code.
    ///
    /// Set by the delegate rather than derived from ``decoration``, like
    /// ``blockLabel`` and for the same kind of reason: whether a control can be
    /// offered is not a question about the parse. A copy chip needs a
    /// pasteboard and a zoom chip needs a window, and one of those is missing
    /// inside a Quick Look extension.
    var offersCopy = false

    /// Whether this fragment draws the chip that opens its content large.
    var offersZoom = false

    /// Whether this fragment draws the `Show source` / `Hide source` chip for
    /// a failed rendered block.
    var offersSourceToggle = false

    /// Whether the source-toggle chip currently represents an expanded code
    /// panel (`Hide source`) rather than a collapsed failure banner (`Show source`).
    var sourceToggleShowingSource = false

    /// The chip under the pointer, drawn brighter than the others.
    var hoveredControl: BlockControl?

    /// Whether the copy chip is showing its confirmation.
    ///
    /// Copying leaves nothing on screen to see — the pasteboard is somewhere
    /// else — so a control that gives no answer reads as one that did nothing,
    /// and the reader clicks it again.
    var copyConfirmed = false

    /// Height the rendered content needs, including its own padding.
    var contentHeight: CGFloat {
        // A drawn table row stands in for text that has been collapsed to
        // nothing, so the row's whole height is the fragment's to add.
        if let tableRow { return tableRow.height }
        if let frontmatter { return frontmatter.height }
        if case .rendered = decoration, let htmlFlow {
            return htmlFlow.height + Metrics.blockPadding * 2
        }
        if let renderedContent {
            return renderedContent.size.height + Metrics.blockPadding * 2
        }
        if let failure = failureLayout {
            return failure.panelHeight + Metrics.blockPadding * 2
        }
        return 0
    }

    // MARK: - Metrics

    /// Extra space above the block, so a code background does not butt
    /// against the paragraph above it.
    override var topMargin: CGFloat {
        switch decoration {
        case .code(let edge, _) where edge.roundsTop: return Metrics.blockPadding + topStrip
        case .callout(_, let edge) where edge.roundsTop: return Metrics.blockPadding + topStrip
        case .frontmatter: return Metrics.blockPadding
        case .rule: return Metrics.rulePadding
        default: return super.topMargin
        }
    }

    /// Height of the strip above a panel's first line.
    ///
    /// Bought by whatever is drawn in it — a label, a control, or both — and
    /// not otherwise, so a block pays for no space nothing occupies. It is the
    /// strip's *existence* that has to be stable, not its contents: a code
    /// panel offering a copy chip keeps the strip whether or not its fence is
    /// labelled, and whether or not the caret is inside it, so moving the caret
    /// through a fence no longer reflows the page around it.
    private var topStrip: CGFloat {
        blockLabel == nil && !offersCopy && !offersSourceToggle
            ? 0 : Metrics.labelHeight(scale: decorationScale)
    }

    /// Vertical band the strip's contents are centred in — the strip itself
    /// plus the padding beneath it, which is empty until the block's first line
    /// of text.
    private var stripBand: CGFloat {
        Metrics.labelHeight(scale: decorationScale) + Metrics.blockPadding
    }

    override var bottomMargin: CGFloat {
        switch decoration {
        case .code(let edge, _) where edge.roundsBottom: Metrics.blockPadding
        case .callout(_, let edge) where edge.roundsBottom: Metrics.blockPadding
        case .frontmatter: Metrics.blockPadding
        case .rule: Metrics.rulePadding
        default: super.bottomMargin
        }
    }

    /// Grown to fit rendered content.
    ///
    /// A formula or diagram is far taller than the collapsed source it stands
    /// in for, and without extending the frame the following paragraph would
    /// be laid out straight over it.
    override var layoutFragmentFrame: CGRect {
        var frame = super.layoutFragmentFrame
        let extra = contentHeight
        if extra > 0 { frame.size.height += extra }
        return frame
    }

    /// The area the fragment actually paints — its text, and whatever it draws
    /// outside it.
    ///
    /// Without widening this, the background is clipped to the text's own
    /// bounds and the padding drawn around it is simply not shown.
    ///
    /// A list marker is drawn in the gutter *left* of the text, so a fragment
    /// that draws one has to claim that space even when it carries no
    /// decoration at all — otherwise the bullet is clipped away at the
    /// fragment's leading edge, which is exactly how it looked.
    override var renderingSurfaceBounds: CGRect {
        var bounds = super.renderingSurfaceBounds
        if decoration != .none { bounds = bounds.union(decorationRect) }
        if let failure = failurePanelRect { bounds = bounds.union(failure) }
        for (_, rect) in inlineMathRects { bounds = bounds.union(rect) }
        // Claimed explicitly rather than left to the panel: an item whose text
        // is *only* its marker reports no indent for the panel to be measured
        // from, and the bullet then lands outside a surface that stops at the
        // fragment's own leading edge — drawn, clipped, and invisible.
        if let gutter = gutterRect { bounds = bounds.union(gutter) }
        return bounds
    }

    /// The gutter a drawn stand-in for a collapsed marker occupies.
    ///
    /// One rule for both stand-ins — the checkbox and the list marker — so
    /// neither can be clipped by a surface that forgot about it.
    var gutterRect: CGRect? {
        let gutter: CGFloat
        let inset: CGFloat
        // How far past the gutter's leading edge the marker's own glyphs
        // reach. The marker is right-aligned in a fixed gutter, so a wide one
        // ("10." — or any number once the text is scaled to 200%) grows
        // leftwards, and a surface that stops at the gutter clips it.
        var overhang: CGFloat = 0
        switch (decoration.taskChecked, listMarker) {
        case (.some, _):
            gutter = Metrics.checkboxGutter(scale: decorationScale)
            inset = Metrics.checkboxInset(scale: decorationScale)
        case (nil, .some(let marker)):
            gutter = Metrics.listMarkerGutter
            inset = 0
            if let palette {
                let width = Self.typographicWidth(of: marker, font: palette.listMarkerFont)
                overhang = max(0, (width ?? 0) + Metrics.listMarkerGap - gutter)
            }
        default:
            return nil
        }

        let x = Self.checkboxX(
            textIndent: textIndent, indentCarriedByFragment: indentCarriedByFragment,
            gutter: gutter, inset: inset)
        guard x.isFinite else { return nil }
        return CGRect(
            x: x - overhang, y: 0, width: gutter + overhang,
            height: max(layoutFragmentFrame.height, 1))
    }

    /// The drawn checkbox rectangle in fragment-local coordinates, if this
    /// fragment represents a task item.
    var checkboxRect: CGRect? {
        guard decoration.taskChecked != nil else { return nil }
        let scale = decorationScale
        let side = Metrics.checkboxSide(scale: scale)
        let x = Self.checkboxX(
            textIndent: textIndent,
            indentCarriedByFragment: indentCarriedByFragment,
            gutter: Metrics.checkboxGutter(scale: scale),
            inset: Metrics.checkboxInset(scale: scale))
        guard x.isFinite else { return nil }
        return CGRect(
            x: x,
            y: (layoutFragmentFrame.height - side) / 2,
            width: side,
            height: side)
    }

    /// The chips this fragment draws, with the rects they occupy in the space
    /// `draw(at:in:)` works in.
    ///
    /// The one place that decides where a control is. Drawing and hit-testing
    /// both read it, so a chip cannot be painted in one place and clicked in
    /// another — which is a control that looks like nothing at all.
    var controlRects: [(control: BlockControl, rect: CGRect)] {
        let scale = decorationScale
        var found: [(BlockControl, CGRect)] = []
        if offersCopy {
            found.append((
                .copy,
                BlockControlLayout.copyRect(
                    inPanel: decorationRect, stripHeight: stripBand, scale: scale)))
        }
        if offersZoom, let content = renderedContentRect {
            found.append((
                .zoom,
                BlockControlLayout.zoomRect(
                    forContent: content, inPanel: decorationRect, scale: scale)))
        }
        if offersSourceToggle {
            let chipWidth = sourceToggleChipWidth
            if sourceToggleShowingSource {
                found.append((
                    .toggleSource,
                    BlockControlLayout.sourceToggleRect(
                        inCodePanel: decorationRect,
                        stripHeight: stripBand,
                        width: chipWidth,
                        hasCopyChip: offersCopy,
                        scale: scale)))
            } else if let panel = failurePanelRect {
                found.append((
                    .toggleSource,
                    BlockControlLayout.sourceToggleRect(
                        inFailurePanel: panel,
                        width: chipWidth,
                        scale: scale)))
            }
        }
        return found
    }

    /// The control a click at `point` — in fragment-local coordinates — lands
    /// on, if any.
    func control(at point: CGPoint) -> BlockControl? {
        let scale = decorationScale
        for (control, rect) in controlRects
        where BlockControlLayout.hitArea(of: rect, scale: scale).contains(point) {
            return control
        }
        return nil
    }

    /// The rect the decoration covers.
    ///
    /// Spans the text container, not the fragment's own width. A layout
    /// fragment is only as wide as the line it holds, so sizing the panel from
    /// it draws a ragged stack of boxes — one per line, each stopping where its
    /// text happens to end — instead of one block.
    ///
    /// It starts at `-indentCarriedByFragment` for the same reason the
    /// checkbox does: `draw(at:in:)` works in a space translated to the
    /// fragment's origin, and TextKit puts an indented paragraph's fragments
    /// *sometimes* at the indent and sometimes at the container's edge. Taking
    /// the indent back out is what makes a callout's accent bar land in one
    /// column instead of stepping right on the lines that carry it — and what
    /// keeps ``renderingSurfaceBounds`` wide enough to include a checkbox
    /// drawn in the gutter to the left of the text.
    /// It covers the fragment's *whole* frame, margins included: TextKit lays
    /// fragments out back to back and counts `topMargin` and `bottomMargin`
    /// inside the frame it hands over, so a panel drawn from `-topMargin`
    /// reaches up into the line above and paints over it — which is what put
    /// the head of a code panel through the last line of the list before it.
    // Internal rather than private so the geometry can be asserted directly:
    // where a panel starts is the whole of the bug this replaced.
    var decorationRect: CGRect {
        let frame = layoutFragmentFrame
        return CGRect(
            x: -indentCarriedByFragment,
            y: 0,
            width: max(containerWidth, frame.width, 1),
            height: frame.height)
    }

    /// Where this fragment's text begins, in fragment-local coordinates.
    ///
    /// Read from the paragraph style the styler applied, not recomputed from
    /// the block's nesting depth: the indent is the styler's decision, and a
    /// second calculation of it here would be a copy that drifts.
    ///
    /// The style rather than the line's own `typographicBounds`, because a
    /// fragment can end with an empty trailing line whose bounds begin at
    /// zero — reading geometry lands on that one and reports no indent at all.
    var textIndent: CGFloat {
        // The paragraph's own text first. A line fragment can be empty, or can
        // hold nothing but collapsed syntax — a list item written `- ` with no
        // text is exactly that — and reading the indent from it then reports
        // none, which puts the bullet in the margin instead of the gutter.
        if let paragraph = (textElement as? NSTextParagraph)?.attributedString,
            paragraph.length > 0,
            let style = paragraph.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
                as? NSParagraphStyle
        {
            return style.firstLineHeadIndent
        }
        for line in textLineFragments where line.attributedString.length > 0 {
            guard let style = line.attributedString.attribute(
                .paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            else { continue }
            return style.firstLineHeadIndent
        }
        return textLineFragments.first?.typographicBounds.origin.x ?? 0
    }

    /// How much of the paragraph's indent is already baked into where this
    /// fragment is drawn.
    ///
    /// `draw(at:in:)` receives a `point` of `(0, 0)` with the context already
    /// translated to the fragment's origin, so anything measured from `point`
    /// is measured from wherever TextKit decided to put the fragment — and for
    /// an indented paragraph that is *sometimes* the indent and sometimes the
    /// container's edge. Subtracting this makes the arithmetic independent of
    /// which, since whatever the frame already contributes is taken back out.
    var indentCarriedByFragment: CGFloat {
        let padding = textLayoutManager?.textContainer?.lineFragmentPadding ?? 0
        return max(layoutFragmentFrame.origin.x - padding, 0)
    }

    /// Leading edge of a task item's checkbox, in the drawing space `point`
    /// establishes.
    ///
    /// Kept as a pure function of four measurements so the invariant that
    /// matters — the box lands immediately left of the item's own text, at the
    /// same place on screen however TextKit expresses the fragment's origin —
    /// can be tested without a window. See ``MarkdownLayoutFragment/checkboxX``.
    static func checkboxX(
        textIndent: CGFloat,
        indentCarriedByFragment: CGFloat,
        gutter: CGFloat,
        inset: CGFloat
    ) -> CGFloat {
        textIndent - indentCarriedByFragment - gutter + inset
    }

    /// Usable width of the text container, or the fragment's own as a
    /// fallback before layout has settled.
    private var containerWidth: CGFloat {
        guard let container = textLayoutManager?.textContainer else {
            return super.layoutFragmentFrame.width
        }
        let width = container.size.width - container.lineFragmentPadding * 2
        guard width > 0, width < CGFloat.greatestFiniteMagnitude else {
            return super.layoutFragmentFrame.width
        }
        return width
    }

    // MARK: - Drawing

    /// Re-resolves this fragment's rendered content if it was built for a
    /// superseded generation.
    ///
    /// The eager walk in the view's appearance hook covers what is currently
    /// laid out; this covers everything else — a fragment TextKit kept cached
    /// below the fold is drawn with this check as its only chance to notice
    /// that the appearance changed while it was out of sight.
    ///
    /// Called from `draw(at:in:)` and from mouse hit-testing, both of which
    /// AppKit runs on the main thread, which is what lets it call back into
    /// the view's main-actor resolver.
    ///
    /// A re-render can change the content's height — a theme change alters
    /// `mathFontSize`, where an appearance change does not. The frame TextKit
    /// measured may then be stale by one pass; flagging the view for layout
    /// converges on the next cycle rather than drawing inside the display
    /// call that is already in flight.
    func refreshRenderedContentIfStale(using view: MarkdownTextView) {
        let reference = MainActorFragmentReference(fragment: self)
        MainActor.assumeIsolated {
            let fragment = reference.fragment
            guard let store = fragment.paletteStore else { return }
            let generation = store.generation
            let paletteStale = fragment.stampedGeneration != generation
            let widthStale = fragment.stampedWidthGeneration != view.widthGeneration
            guard paletteStale || widthStale else { return }

            // Drawing runs on the main thread — AppKit's display and event
            // paths both — but the override is formally nonisolated. Keep all
            // mutable fragment access within the checked actor boundary.
            let heightBefore = fragment.contentHeight
            if paletteStale {
                view.resolveRenderedContent(for: fragment)
                fragment.stampedGeneration = generation
            }
            if widthStale {
                view.refreshFragmentForCurrentWidth(fragment)
            }
            if fragment.contentHeight != heightBefore { view.needsLayout = true }
        }
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        if let textView { refreshRenderedContentIfStale(using: textView) }
        switch decoration {
        case .none:
            break
        case .code(let edge, _):
            drawPanel(
                in: context, at: point, edge: edge,
                fill: palette?.codeBackground, border: palette?.codeBorder, bar: nil)
            // Leading, like a callout's. The trailing end of the strip belongs
            // to the copy chip, and two things tucked against one edge is an
            // offset that depends on how long the language happens to be —
            // `javascript` would have run into the chip.
            drawBlockLabel(
                in: context, at: point,
                colour: palette.map { Self.readableSecondaryInk($0.secondaryColor) },
                alignment: .leading)
        case .callout(let kind, let edge):
            let accent = palette?.calloutAccent(kind)
            drawPanel(
                in: context, at: point, edge: edge,
                fill: accent?.copy(alpha: SemanticPalette.calloutFillAlpha), border: nil, bar: accent)
            drawBlockLabel(in: context, at: point, colour: accent, alignment: .leading)
        case .quote(_, let depth):
            drawQuoteBars(in: context, at: point, depth: depth)
        case .rule:
            drawRule(in: context, at: point)
        case .rendered:
            if htmlFlow != nil {
                drawHTMLFlow(in: context, at: point)
            } else {
                drawRenderedContent(in: context, at: point)
            }
        case .task(let checked):
            drawCheckbox(checked: checked, in: context, at: point)
        case .tableRow(let isHeader, let isLast):
            drawTableRow(isHeader: isHeader, isLast: isLast, in: context, at: point)
        case .frontmatter:
            drawFrontmatter(in: context, at: point)
        }

        if listMarker != nil { drawListMarker(in: context, at: point) }
        drawInlinePills(in: context, at: point)
        drawInlineMath(in: context, at: point)
        drawControls(in: context, at: point)

        super.draw(at: point, in: context)
    }

    /// Draws the rounded background, joined across the block's lines.
    ///
    /// Only the first and last lines round their corners; the middle draws
    /// square so consecutive fragments meet without a seam. The border follows
    /// the same rule and additionally *omits* the horizontal edges a middle
    /// piece would draw — a line across the panel at every line break.
    private func drawPanel(
        in context: CGContext,
        at point: CGPoint,
        edge: BlockEdge,
        fill: CGColor?,
        border: CGColor?,
        bar: CGColor?
    ) {
        let rect = decorationRect.offsetBy(dx: point.x, dy: point.y)
        context.saveGState()
        defer { context.restoreGState() }

        if let fill {
            context.addPath(Self.panelPath(in: rect, edge: edge))
            context.setFillColor(fill)
            context.fillPath()
        }

        if let border {
            // Half a point in, so a one-point stroke lands on the pixel grid
            // rather than straddling it and drawing two grey rows.
            let inset = rect.insetBy(dx: 0.5, dy: 0)
            context.addPath(Self.panelBorderPath(in: inset, edge: edge))
            context.setStrokeColor(border)
            context.setLineWidth(1)
            context.strokePath()
        }

        if let bar {
            let barRect = CGRect(
                x: rect.minX, y: rect.minY,
                width: Metrics.barWidth, height: rect.height)
            context.setFillColor(bar)
            context.fill(barRect)
        }
    }

    /// Bar frames for a blockquote nested `depth` levels deep, clamped inside `rect`.
    static func quoteBarRects(in rect: CGRect, depth: Int) -> [CGRect] {
        let levels = max(depth, 1)
        var bars: [CGRect] = []
        bars.reserveCapacity(levels)
        for level in 0..<levels {
            let x = rect.minX + CGFloat(level) * Metrics.quoteIndentStep
            let available = rect.maxX - x
            guard available > 0 else { break }
            let width = min(Metrics.barWidth, available)
            bars.append(CGRect(x: x, y: rect.minY, width: width, height: rect.height))
        }
        return bars
    }

    private func drawQuoteBars(in context: CGContext, at point: CGPoint, depth: Int) {
        guard let barColor = palette?.quoteColor else { return }
        let rect = decorationRect.offsetBy(dx: point.x, dy: point.y)
        let bars = Self.quoteBarRects(in: rect, depth: depth)
        guard !bars.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(barColor)
        for barRect in bars {
            context.fill(barRect)
        }
    }

    /// The panel's outline, rounded only on the edges this piece owns.
    private static func panelPath(in rect: CGRect, edge: BlockEdge) -> CGPath {
        let radius = Metrics.cornerRadius
        let top = edge.roundsTop ? radius : 0
        let bottom = edge.roundsBottom ? radius : 0
        let path = CGMutablePath()

        path.move(to: CGPoint(x: rect.minX + top, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - top, y: rect.minY))
        if top > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.minY + top),
                radius: top)
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottom))
        if bottom > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.maxX - bottom, y: rect.maxY),
                radius: bottom)
        }
        path.addLine(to: CGPoint(x: rect.minX + bottom, y: rect.maxY))
        if bottom > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.minX, y: rect.maxY - bottom),
                radius: bottom)
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + top))
        if top > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                tangent2End: CGPoint(x: rect.minX + top, y: rect.minY),
                radius: top)
        }
        path.closeSubpath()
        return path
    }

    /// The strokable part of the outline: the sides always, and a horizontal
    /// edge only where the block actually ends.
    private static func panelBorderPath(in rect: CGRect, edge: BlockEdge) -> CGPath {
        let radius = Metrics.cornerRadius
        let top = edge.roundsTop ? radius : 0
        let bottom = edge.roundsBottom ? radius : 0
        let path = CGMutablePath()

        // Left side, top to bottom, taking in whichever corners are ours.
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + top))
        if top > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                tangent2End: CGPoint(x: rect.minX + top, y: rect.minY),
                radius: top)
            path.addLine(to: CGPoint(x: rect.maxX - top, y: rect.minY))
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.minY + top),
                radius: top)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottom))
        } else {
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - bottom))
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottom))
        }

        if bottom > 0 {
            // Continue from the right side around the foot and back up.
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.maxX - bottom, y: rect.maxY),
                radius: bottom)
            path.addLine(to: CGPoint(x: rect.minX + bottom, y: rect.maxY))
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.minX, y: rect.maxY - bottom),
                radius: bottom)
            if top > 0 { path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + top)) }
        }
        return path
    }

    /// Which end of the top strip a label sits at.
    private enum LabelAlignment {
        case leading
        case trailing
    }

    // MARK: - Measured lines

    /// A Core Text line and its metrics, built once and reused across draws.
    struct MeasuredLine {
        let line: CTLine
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
    }

    /// Everything that changes a line's ink apart from its colour.
    struct LineKey: Hashable {
        let text: String
        let fontName: String
        let fontSize: CGFloat
        let kern: Double
    }

    /// Lines drawn in strips and gutters, cached by ``LineKey``.
    ///
    /// A fragment repaints often — hover ticks, copy confirmations, scroll
    /// damage — and every pass used to build an attributed string, a Core
    /// Text line, and its metrics again. Colour is deliberately absent from
    /// the key: the cached line sets `kCTForegroundColorFromContextAttributeName`,
    /// so ``CTLineDraw`` reads the context's fill colour and one line serves
    /// every tint the palette can produce. It lives on the fragment and dies
    /// with it, so nothing here needs a bound of its own. Draw-time only;
    /// layout metrics never consult it.
    var measuredLines: [LineKey: MeasuredLine] = [:]

    /// Secondary ink with at least 0.75 opacity so small Core Text glyphs
    /// (code block labels, list markers, and source-toggle chip labels) meet
    /// WCAG 2.2 SC 1.4.3 (>= 4.5:1) while preserving higher Increase Contrast
    /// opacities.
    private static func readableSecondaryInk(_ secondary: CGColor) -> CGColor {
        secondary.alpha >= 0.75 ? secondary : (secondary.copy(alpha: 0.75) ?? secondary)
    }

    /// The line for `text`, measuring it on first use.
    private func measuredLine(text: String, font: CTFont, kern: Double) -> MeasuredLine {
        let key = LineKey(
            text: text,
            fontName: CTFontCopyPostScriptName(font) as String,
            fontSize: CTFontGetSize(font),
            kern: kern)
        if let cached = measuredLines[key] { return cached }

        var attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorFromContextAttributeName: kCFBooleanTrue as CFBoolean,
        ]
        if kern != 0 { attributes[kCTKernAttributeName] = kern as CFNumber }
        guard
            let attributed = CFAttributedStringCreate(
                nil, text as CFString, attributes as CFDictionary)
        else { return Self.emptyMeasuredLine }

        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        let value = MeasuredLine(line: line, width: width, ascent: ascent, descent: descent)
        measuredLines[key] = value
        return value
    }

    /// What a line that could not be built measures: nothing.
    private static let emptyMeasuredLine = MeasuredLine(
        line: CTLineCreateWithAttributedString(
            CFAttributedStringCreate(nil, "" as CFString, nil)!),
        width: 0, ascent: 0, descent: 0)

    /// Draws the label standing in for the block's collapsed opening line.
    private func drawBlockLabel(
        in context: CGContext,
        at point: CGPoint,
        colour: CGColor?,
        alignment: LabelAlignment
    ) {
        guard let label = blockLabel, !label.isEmpty, let palette, let colour else { return }
        let rect = decorationRect.offsetBy(dx: point.x, dy: point.y)

        // Small caps read as a label rather than as a very short line of
        // text, and the tracking is what keeps them from setting solid.
        let measured = measuredLine(text: label, font: palette.labelFont, kern: 0.6)

        let x: CGFloat
        switch alignment {
        case .leading: x = rect.minX + Metrics.panelInset
        case .trailing: x = rect.maxX - measured.width - Metrics.panelInset
        }
        // Centred in the strip the label's own height bought.
        let top = rect.minY
            + (stripBand - measured.ascent - measured.descent) / 2

        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(colour)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: x, y: top + measured.ascent)
        CTLineDraw(measured.line, context)
    }

    /// Draws the bullet or number standing in for a collapsed list marker.
    ///
    /// Placed by the same arithmetic as the checkbox, and for the same reason:
    /// TextKit hands some fragments an origin that already includes the
    /// paragraph's indent and some one that does not, so anything measured
    /// from `point` alone lands in a different column on alternate items.
    private func drawListMarker(in context: CGContext, at point: CGPoint) {
        guard let marker = listMarker, let palette else { return }
        let x = point.x + Self.checkboxX(
            textIndent: textIndent,
            indentCarriedByFragment: indentCarriedByFragment,
            gutter: Metrics.listMarkerGutter,
            inset: 0)

        let measured = measuredLine(text: marker, font: palette.listMarkerFont, kern: 0)

        // Right-aligned in its gutter, so "9." and "10." share an edge with
        // the text rather than with each other's first digit.
        let right = x + Metrics.listMarkerGutter - Metrics.listMarkerGap
        // On the first line's baseline: the marker belongs to the line it
        // opens, not to the middle of a wrapped paragraph.
        let baseline = point.y + (firstLineBaseline ?? measured.ascent)

        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(Self.readableSecondaryInk(palette.secondaryColor))
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: right - measured.width, y: baseline)
        CTLineDraw(measured.line, context)
    }

    // MARK: - Controls

    /// Draws the block's chips: the one that copies its code, the one that
    /// opens its picture.
    ///
    /// Drawn *after* the panel and before the text, so a chip sits on the
    /// decoration it belongs to; a code line long enough to reach the strip
    /// would otherwise be painted over by its own block's control.
    private func drawControls(in context: CGContext, at point: CGPoint) {
        guard let palette else { return }
        let scale = palette.scale
        let cornerRadius = BlockControlLayout.radius(scale: scale)
        let glyphInset = Metrics.controlGlyphInset(scale: scale)
        for (control, rect) in controlRects {
            let placed = rect.offsetBy(dx: point.x, dy: point.y)
            guard placed.width > 0, placed.height > 0 else { continue }

            context.saveGState()
            let path = CGPath(
                roundedRect: placed, cornerWidth: cornerRadius,
                cornerHeight: cornerRadius, transform: nil)
            context.addPath(path)
            context.setFillColor(
                hoveredControl == control ? palette.controlHighlight : palette.controlBackground)
            context.fillPath()

            context.addPath(
                CGPath(
                    roundedRect: placed.insetBy(dx: 0.5, dy: 0.5),
                    cornerWidth: cornerRadius,
                    cornerHeight: cornerRadius, transform: nil))
            context.setStrokeColor(palette.controlBorder)
            context.setLineWidth(1)
            context.strokePath()

            // The glyph is drawn in a square inside the chip, so both controls
            // are the same weight however wide their chip is.
            let side = min(placed.height - glyphInset * 2, placed.width)
            let glyph = CGRect(
                x: placed.midX - side / 2, y: placed.midY - side / 2,
                width: side, height: side)
            context.setLineWidth(1.2)
            context.setLineCap(.round)
            context.setLineJoin(.round)

            switch control {
            case .copy:
                if copyConfirmed {
                    drawTick(in: glyph, context: context, colour: palette.accent)
                } else {
                    drawCopyGlyph(in: glyph, context: context, palette: palette)
                }
            case .zoom:
                drawZoomGlyph(in: glyph, context: context, colour: palette.secondaryColor)
            case .toggleSource:
                let measured = measuredLine(
                    text: sourceToggleTitle, font: palette.labelFont, kern: 0)
                context.setFillColor(Self.readableSecondaryInk(palette.secondaryColor))
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context.textPosition = CGPoint(
                    x: placed.midX - measured.width / 2,
                    y: placed.midY + (measured.ascent - measured.descent) / 2)
                CTLineDraw(measured.line, context)
            }
            context.restoreGState()
        }
    }

    /// Two sheets, one behind the other: the icon every reader already knows
    /// means "copy".
    private func drawCopyGlyph(
        in glyph: CGRect, context: CGContext, palette: BlockDecorationPalette
    ) {
        let sheet = glyph.width * 0.72
        let back = CGRect(
            x: glyph.maxX - sheet, y: glyph.minY, width: sheet, height: sheet)
        let front = CGRect(
            x: glyph.minX, y: glyph.maxY - sheet, width: sheet, height: sheet)

        context.setStrokeColor(palette.secondaryColor)
        context.addPath(CGPath(roundedRect: back, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        context.strokePath()

        // The front sheet is filled with the chip's own colour before it is
        // stroked, so it reads as being *in front* rather than as two squares
        // crossing each other.
        let path = CGPath(roundedRect: front, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
        context.addPath(path)
        context.setFillColor(
            hoveredControl == .copy ? palette.controlHighlight : palette.controlBackground)
        context.fillPath()
        context.addPath(path)
        context.strokePath()
    }

    /// Four corners pointing outward — the expand glyph, rather than a
    /// magnifier: this opens the picture, it does not enlarge it in place.
    private func drawZoomGlyph(in glyph: CGRect, context: CGContext, colour: CGColor) {
        let arm = glyph.width * 0.36
        context.setStrokeColor(colour)
        for corner in [(true, true), (false, true), (true, false), (false, false)] {
            let x = corner.0 ? glyph.minX : glyph.maxX
            let y = corner.1 ? glyph.minY : glyph.maxY
            let dx = corner.0 ? arm : -arm
            let dy = corner.1 ? arm : -arm
            context.move(to: CGPoint(x: x + dx, y: y))
            context.addLine(to: CGPoint(x: x, y: y))
            context.addLine(to: CGPoint(x: x, y: y + dy))
        }
        context.strokePath()
    }

    /// The same tick a checked checkbox draws, sized to a chip.
    private func drawTick(in glyph: CGRect, context: CGContext, colour: CGColor) {
        context.setStrokeColor(colour)
        context.setLineWidth(1.6)
        context.move(to: CGPoint(x: glyph.minX, y: glyph.midY))
        context.addLine(to: CGPoint(x: glyph.minX + glyph.width * 0.32, y: glyph.maxY - 1))
        context.addLine(to: CGPoint(x: glyph.maxX, y: glyph.minY + 1))
        context.strokePath()
    }

    /// Draws a rounded pill behind every run of inline code on this fragment's
    /// lines.
    ///
    /// The styler marks the runs and this measures them, for the reason the
    /// panel is drawn here too: `.backgroundColor` fills the whole line box,
    /// so a code word inside a heading is given a slab as tall as the heading
    /// and touching the paragraph under it.
    ///
    /// Per *line fragment*, so a span that wraps gets a pill on each line it
    /// occupies rather than one box spanning the gap between them.
    private func drawInlinePills(in context: CGContext, at point: CGPoint) {
        guard let palette else { return }
        drawPills(inlineCodeRects, fill: palette.inlineCodeFill, in: context, at: point)
        let highlights = highlightRects
        if let outline = palette.highlightOutline, !highlights.isEmpty {
            context.saveGState()
            clipOutSelection(in: context, at: point)
            drawPills(highlights, fill: palette.highlightFill, in: context, at: point)
            context.restoreGState()
            drawPills(tagRects, fill: palette.tagFill, in: context, at: point)
            // Last, so a tag that ends the highlight does not cover its edge.
            for rect in highlights {
                Self.strokePill(
                    rect.offsetBy(dx: point.x, dy: point.y), colour: outline, in: context)
            }
        } else {
            drawPills(highlights, fill: palette.highlightFill, in: context, at: point)
            drawPills(tagRects, fill: palette.tagFill, in: context, at: point)
        }
    }

    private func drawPills(
        _ rects: [CGRect], fill: CGColor, in context: CGContext, at point: CGPoint
    ) {
        for rect in rects {
            Self.fillPill(rect.offsetBy(dx: point.x, dy: point.y), colour: fill, in: context)
        }
    }

    private static func fillPill(_ rect: CGRect, colour: CGColor, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(colour)
        context.addPath(pillPath(in: rect, radius: Metrics.inlineCodeRadius))
        context.fillPath()
    }

    /// Strokes the inside edge of a pill, so the outline takes no more room than
    /// the fill does and nothing that clips to the fill can cut it.
    private static func strokePill(_ rect: CGRect, colour: CGColor, in context: CGContext) {
        let inset = Metrics.highlightOutlineWidth / 2
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(colour)
        context.setLineWidth(Metrics.highlightOutlineWidth)
        context.addPath(
            pillPath(
                in: rect.insetBy(dx: inset, dy: inset),
                radius: Metrics.inlineCodeRadius - inset))
        context.strokePath()
    }

    /// `CGPath` traps on a corner larger than half a side, so a pill narrower
    /// than its corners gets smaller ones.
    private static func pillPath(in rect: CGRect, radius: CGFloat) -> CGPath {
        let corner = max(min(radius, rect.width / 2, rect.height / 2), 0)
        return CGPath(
            roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
    }

    /// Keeps what is drawn next off the selected characters.
    ///
    /// AppKit paints the selection under the fragment, and a dark highlight is
    /// opaque enough to bury it. Leaving the fill out there makes selected words
    /// look the same inside a highlight as anywhere else, and the outline still
    /// says where the highlight is. Without an outline nothing would, so this
    /// is only for appearances that draw one.
    ///
    /// Nothing has to ask for the repaint: the cut-out never leaves the selected
    /// text, which AppKit redraws whenever the selection changes.
    private func clipOutSelection(in context: CGContext, at point: CGPoint) {
        for rect in selectionRects {
            let hole = rect.offsetBy(dx: point.x, dy: point.y)
            context.addRect(context.boundingBoxOfClipPath.union(hole))
            context.addRect(hole)
            context.clip(using: .evenOdd)
        }
    }

    /// Where AppKit paints the selection within this fragment, in the same
    /// space as ``highlightRects``.
    var selectionRects: [CGRect] {
        guard let manager = textLayoutManager else { return [] }
        let frame = layoutFragmentFrame
        var rects: [CGRect] = []
        for selected in manager.textSelections.flatMap(\.textRanges) where !selected.isEmpty {
            // Clamped first: a selection can run the length of the document.
            guard let here = selected.intersection(rangeInElement), !here.isEmpty else { continue }
            manager.enumerateTextSegments(
                in: here, type: .selection, options: [.rangeNotRequired]
            ) { _, segment, _, _ in
                if segment.width > 0, segment.height > 0 {
                    rects.append(segment.offsetBy(dx: -frame.minX, dy: -frame.minY))
                }
                return true
            }
        }
        return rects
    }

    /// Draws typeset inline formulae over the transparent source runs that
    /// reserve their geometry.
    private func drawInlineMath(in context: CGContext, at point: CGPoint) {
        let runs = inlineMathRects
        guard !runs.isEmpty else { return }

        for (run, local) in runs {
            let rect = local.offsetBy(dx: point.x, dy: point.y)
            context.saveGState()
            // The fragment draws in a flipped text view. Normalise the bitmap
            // the same way block formulae and images are normalised.
            context.translateBy(x: 0, y: rect.midY)
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: 0, y: -rect.midY)
            context.draw(run.image, in: rect)
            context.restoreGState()
        }
    }

    /// Formula payloads and their exact fragment-local drawing rectangles.
    ///
    /// Per line, like inline-code pills: a line fragment's character offsets
    /// and baseline are the only geometry TextKit guarantees to agree with
    /// where it will draw the surrounding prose.
    var inlineMathRects: [(run: InlineMathRun, rect: CGRect)] {
        var rects: [(InlineMathRun, CGRect)] = []
        for line in textLineFragments {
            let string = line.attributedString
            let whole = NSRange(location: 0, length: string.length)
            guard whole.length > 0 else { continue }

            string.enumerateAttribute(.inlineMathRun, in: whole) { value, range, _ in
                guard let run = value as? InlineMathRun, range.length > 0 else { return }
                // NSTextLineFragment.attributedString is the complete source
                // paragraph, not just the characters laid out on this visual
                // line. Without this ownership check, a formula is painted
                // once on every wrapped line in the paragraph.
                guard NSIntersectionRange(range, line.characterRange).length > 0 else { return }
                let bounds = line.typographicBounds
                let x = bounds.origin.x + line.locationForCharacter(at: range.location).x
                let baseline = bounds.origin.y + line.glyphOrigin.y
                let rect = CGRect(
                    x: x, y: baseline + run.baselineFromBottom - run.size.height,
                    width: run.size.width, height: run.size.height)
                guard rect.width > 0, rect.height > 0,
                    rect.origin.x.isFinite, rect.origin.y.isFinite,
                    rect.width.isFinite, rect.height.isFinite
                else { return }
                rects.append((run, rect))
            }
        }
        return rects
    }

    /// The pills this fragment would draw, in the space `draw(at:in:)` works
    /// in — which is the fragment's own frame, with the origin at its top left.
    ///
    /// Exposed so the geometry can be asserted against TextKit's own answer for
    /// where those characters are, rather than against a screenshot.
    var inlineCodeRects: [CGRect] { runRects(for: .inlineCodeRun) }

    /// Highlight pills, sized to the type the same way inline code is.
    var highlightRects: [CGRect] { runRects(for: .highlightRun) }

    /// Tag pills.
    var tagRects: [CGRect] { runRects(for: .tagRun) }

    private func runRects(for attribute: NSAttributedString.Key) -> [CGRect] {
        var rects: [CGRect] = []
        for line in textLineFragments {
            let string = line.attributedString
            let whole = NSRange(location: 0, length: string.length)
            guard whole.length > 0 else { continue }

            string.enumerateAttribute(attribute, in: whole) { value, range, _ in
                guard value != nil, range.length > 0 else { return }
                guard let rect = pillRect(for: range, in: line) else { return }
                rects.append(rect)
            }
        }
        return rects
    }

    /// The pill for one run, or `nil` if the line cannot place it.
    ///
    /// Everything is guarded: `locationForCharacter` is asked about indices
    /// this fragment owns, but a run whose glyphs are all collapsed measures
    /// zero, and a rect of zero or non-finite size handed to Core Graphics is
    /// a drawing bug that shows up as a missing frame rather than as an error.
    private func pillRect(for range: NSRange, in line: NSTextLineFragment) -> CGRect? {
        let length = line.attributedString.length
        let first = min(max(range.location, 0), length)
        let last = min(NSMaxRange(range), length)
        guard last > first else { return nil }

        let bounds = line.typographicBounds
        let start = line.locationForCharacter(at: first).x
        // A run reaching the end of the line is measured to the line's own
        // edge: `locationForCharacter` is asked only about indices the line
        // certainly owns.
        let end = last < length ? line.locationForCharacter(at: last).x : bounds.width
        let width = end - start
        guard width > 0.5, width.isFinite, start.isFinite else { return nil }

        // Sized to the type, not to the leading: the pill hugs the glyphs so
        // consecutive lines of prose keep an even rhythm.
        let height = min(bounds.height, Metrics.inlineCodeHeight(for: font(of: range, in: line)))
        guard height > 0, height.isFinite else { return nil }

        return CGRect(
            x: bounds.origin.x + start - Metrics.inlineCodePadding,
            y: bounds.origin.y + (bounds.height - height) / 2,
            width: width + Metrics.inlineCodePadding * 2,
            height: height)
    }

    /// The font a run is set in, for sizing its pill.
    private func font(of range: NSRange, in line: NSTextLineFragment) -> NSFont? {
        guard range.location < line.attributedString.length else { return nil }
        return line.attributedString.attribute(.font, at: range.location, effectiveRange: nil)
            as? NSFont
    }

    /// Distance from the fragment's top to the baseline of its first line.
    private var firstLineBaseline: CGFloat? {
        guard let first = textLineFragments.first else { return nil }
        return first.typographicBounds.origin.y + first.glyphOrigin.y
    }

    /// Draws a single line of text with Core Text.
    ///
    /// Core Text rather than `NSString.draw`: the fragment may draw off the
    /// main actor, and AppKit's string drawing is not safe there.
    private func drawLabel(
        _ text: String,
        font: CTFont,
        color: CGColor,
        at origin: CGPoint,
        in context: CGContext
    ) {
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
        ]
        guard let attributed = CFAttributedStringCreate(
            nil, text as CFString, attributes as CFDictionary)
        else { return }
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)

        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: origin.x, y: origin.y + ascent)
        CTLineDraw(line, context)
    }

    /// Top of whatever stands in for the block's text, in the space
    /// `draw(at:in:)` works in.
    ///
    /// Below the (collapsed) source, which is why it is measured from
    /// `super.layoutFragmentFrame` and not from the override: the override has
    /// already added the content's own height, and measuring from it would put
    /// the content below the room reserved for it.
    var contentTop: CGFloat {
        super.layoutFragmentFrame.height + Metrics.blockPadding
    }

    /// Where the formula, diagram, or picture is drawn, in fragment-local
    /// coordinates.
    ///
    /// Exposed for the same reason ``decorationRect`` and ``inlineCodeRects``
    /// are: where this lands, and which way up it is, is the whole of two bugs
    /// this has had — and asserting geometry beats inferring it from a
    /// screenshot.
    var renderedContentRect: CGRect? {
        guard let rendered = renderedContent, rendered.cgImage != nil else { return nil }
        return CGRect(
            x: Metrics.blockPadding, y: contentTop,
            width: rendered.size.width, height: rendered.size.height)
    }

    /// Draws a formula, diagram, or image where the source text would be.
    private func drawRenderedContent(in context: CGContext, at point: CGPoint) {
        if reservesPendingBand, let rendered = renderedContent {
            drawPendingBand(
                CGRect(
                    x: point.x + Metrics.blockPadding,
                    y: point.y + contentTop,
                    width: rendered.size.width,
                    height: rendered.size.height),
                in: context)
            return
        }

        if let rendered = renderedContent, let image = rendered.cgImage,
            let local = renderedContentRect
        {
            let rect = local.offsetBy(dx: point.x, dy: point.y)
            context.saveGState()
            defer { context.restoreGState() }
            // The text context is flipped — `NSTextView` is a flipped view — and
            // `CGContext.draw` puts an image's first row at the *bottom* of the
            // rect in the current space. Reflecting about the rect's own middle
            // therefore leaves the rect where it is and turns the picture the
            // right way up.
            //
            // Correct for every image because `RenderedContent` normalises them
            // to one orientation. It did not, and a Mermaid diagram was drawn
            // bottom-up next to a formula that was not: the flip happened to
            // suit a bitmap captured from a flipped AppKit view, which is what
            // the formula came from and nothing else did.
            context.translateBy(x: 0, y: rect.midY)
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: 0, y: -rect.midY)
            context.draw(image, in: rect)
            return
        }

        // Never a silent blank: an empty space where a diagram should be is
        // indistinguishable from one the app cannot render.
        if let failure = renderFailure {
            drawFailure(
                failure.reason, in: context, at: CGPoint(x: point.x, y: point.y + contentTop))
        }
    }

    /// Filled panel standing in for a bitmap that is still rasterising.
    ///
    /// The height is the placeholder's, so a vector whose header size matches
    /// the draw does not move when the pixels arrive. A diagram's cropped
    /// size is not known yet; this band is short on purpose, and the fragment
    /// is relaid out — that fragment only — when the real picture lands.
    private func drawPendingBand(_ rect: CGRect, in context: CGContext) {
        guard let palette else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(
            CGPath(
                roundedRect: rect, cornerWidth: Metrics.cornerRadius,
                cornerHeight: Metrics.cornerRadius, transform: nil))
        context.setFillColor(palette.codeBackground)
        context.fillPath()
        let inset = rect.insetBy(dx: 0.5, dy: 0.5)
        context.addPath(
            CGPath(
                roundedRect: inset, cornerWidth: Metrics.cornerRadius,
                cornerHeight: Metrics.cornerRadius, transform: nil))
        context.setStrokeColor(palette.codeBorder)
        context.setLineWidth(1)
        context.strokePath()
    }

    /// Names the kind of content that failed, so a library's own error message
    /// arrives attached to something the reader can act on.
    ///
    /// A bare `invalidHeader("…")` says nothing about *which* block of a note
    /// is wrong, and the source it belongs to is collapsed behind this strip —
    /// putting the caret in the block is what brings it back.
    private var failureSubject: String? {
        switch decoration.rendered?.kind {
        case .math: "Formula"
        case .diagram: "Diagram"
        case .image: "Image"
        case .htmlFlow: "Image"
        case .noteEmbed: "Embedded note"
        case .htmlComment, nil: nil
        }
    }

    /// Label drawn inside the source-toggle disclosure chip.
    var sourceToggleTitle: String {
        sourceToggleShowingSource ? "Hide source" : "Show source"
    }

    private static var fallbackFailureFont: CTFont {
        CTFontCreateUIFontForLanguage(.smallSystem, 11, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, 11, nil)
    }

    private static var fallbackLabelFont: CTFont {
        CTFontCreateUIFontForLanguage(.smallSystem, 9, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, 9, nil)
    }

    /// Measured width of the `Show source` / `Hide source` chip.
    ///
    /// Pure Core Text measurement without touching `measuredLines`, because
    /// layout metrics (`contentHeight`, `controlRects`) consult this outside
    /// draw time.
    private var sourceToggleChipWidth: CGFloat {
        let font = palette?.labelFont ?? Self.fallbackLabelFont
        let textWidth = Self.typographicWidth(of: sourceToggleTitle, font: font) ?? 64
        return ceil(textWidth) + BlockControlLayout.toggleHorizontalPadding(scale: decorationScale) * 2
    }

    /// Width of `text` set in `font`, measured without `measuredLines` so
    /// geometry read outside draw time can use it.
    private static func typographicWidth(of text: String, font: CTFont) -> CGFloat? {
        guard let attributed = CFAttributedStringCreate(
            nil, text as CFString, [kCTFontAttributeName: font] as CFDictionary)
        else { return nil }
        let line = CTLineCreateWithAttributedString(attributed)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    /// The full diagnostic text shown in a failure banner.
    var failureText: String? {
        guard let reason = renderFailure?.reason else { return nil }
        return failureSubject.map { "\($0): \(reason)" } ?? reason
    }

    /// Measured geometry for a wrapped Core Text failure banner.
    struct FailureBannerLayout {
        let panelWidth: CGFloat
        let panelHeight: CGFloat
        let textOrigin: CGPoint
        let textWidth: CGFloat
        let textHeight: CGFloat
        let lineCount: Int
        let text: String
    }

    private var failureLayout: FailureBannerLayout? {
        guard let text = failureText else { return nil }
        let font = palette?.failureFont ?? Self.fallbackFailureFont
        let panelWidth = max(containerWidth - Metrics.blockPadding, 80)
        let reservedChipWidth: CGFloat = offersSourceToggle ? sourceToggleChipWidth : 0
        return Self.measureFailureBanner(
            text: text,
            font: font,
            panelWidth: panelWidth,
            reservedChipWidth: reservedChipWidth,
            scale: decorationScale)
    }

    /// Fragment-local rectangle of the failure banner panel, if this fragment
    /// is showing a render failure.
    var failurePanelRect: CGRect? {
        guard let layout = failureLayout else { return nil }
        return CGRect(
            x: 0,
            y: contentTop,
            width: layout.panelWidth,
            height: layout.panelHeight)
    }

    /// Number of wrapped lines laid out in the failure banner, or 0 if none.
    var failureLineCount: Int {
        failureLayout?.lineCount ?? 0
    }

    private static func makeFailureAttributedString(
        text: String, font: CTFont, color: CGColor?
    ) -> CFAttributedString? {
        var lineBreak = CTLineBreakMode.byWordWrapping
        var lineSpacing = Metrics.failureLineSpacing
        let paragraphStyle = withUnsafePointer(to: &lineBreak) { breakPtr in
            withUnsafePointer(to: &lineSpacing) { spacingPtr in
                var settings = [
                    CTParagraphStyleSetting(
                        spec: .lineBreakMode,
                        valueSize: MemoryLayout<CTLineBreakMode>.size,
                        value: breakPtr),
                    CTParagraphStyleSetting(
                        spec: .lineSpacingAdjustment,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: spacingPtr),
                ]
                return CTParagraphStyleCreate(&settings, settings.count)
            }
        }
        var attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTParagraphStyleAttributeName: paragraphStyle,
        ]
        if let color {
            attributes[kCTForegroundColorAttributeName] = color
        }
        return CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)
    }

    /// Measures a wrapped failure banner using Core Text (`CTFramesetter`),
    /// reserving trailing room for the `Show source` chip when offered.
    static func measureFailureBanner(
        text: String,
        font: CTFont,
        panelWidth: CGFloat,
        reservedChipWidth: CGFloat,
        scale: CGFloat = 1.0
    ) -> FailureBannerLayout {
        let clampedPanelWidth = max(panelWidth, 80)
        let horizontalInset = Metrics.panelInset
        let verticalInset = Metrics.blockPadding
        let chipInset = BlockControlLayout.inset(scale: scale)
        let chipHeight = BlockControlLayout.height(scale: scale)

        let textOrigin: CGPoint
        let textWidth: CGFloat
        if reservedChipWidth > 0 {
            let inlineWidth =
                clampedPanelWidth - horizontalInset * 2 - reservedChipWidth - Metrics.blockPadding
            if inlineWidth >= Metrics.minimumInlineFailureTextWidth {
                textWidth = inlineWidth
                textOrigin = CGPoint(x: horizontalInset, y: verticalInset)
            } else {
                textWidth = max(clampedPanelWidth - horizontalInset * 2, 40)
                textOrigin = CGPoint(
                    x: horizontalInset,
                    y: chipInset + chipHeight + Metrics.blockPadding)
            }
        } else {
            textWidth = max(clampedPanelWidth - horizontalInset * 2, 40)
            textOrigin = CGPoint(x: horizontalInset, y: verticalInset)
        }

        let textHeight: CGFloat
        let lineCount: Int
        if let attributed = makeFailureAttributedString(text: text, font: font, color: nil) {
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let constraints = CGSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter, CFRange(location: 0, length: 0), nil, constraints, nil)
            textHeight = max(ceil(suggested.height), Metrics.minimumFailureTextHeight)
            let framePath = CGPath(
                rect: CGRect(x: 0, y: 0, width: textWidth, height: textHeight + 2),
                transform: nil)
            let frame = CTFramesetterCreateFrame(
                framesetter, CFRange(location: 0, length: 0), framePath, nil)
            lineCount = max(CFArrayGetCount(CTFrameGetLines(frame)), 1)
        } else {
            textHeight = Metrics.minimumFailureTextHeight
            lineCount = 1
        }

        let chipFloor: CGFloat = reservedChipWidth > 0
            ? chipInset * 2 + chipHeight
            : 0
        let panelHeight = max(
            textOrigin.y + textHeight + verticalInset,
            chipFloor,
            Metrics.minimumFailurePanelHeight)

        return FailureBannerLayout(
            panelWidth: clampedPanelWidth,
            panelHeight: panelHeight,
            textOrigin: textOrigin,
            textWidth: textWidth,
            textHeight: textHeight,
            lineCount: lineCount,
            text: text)
    }

    /// Draws a wrapped plain-language explanation where content could not be
    /// rendered, using Core Text (`CTFramesetter`) for off-main-actor safety.
    private func drawFailure(_ reason: String, in context: CGContext, at point: CGPoint) {
        guard let palette, let layout = failureLayout else { return }
        let rect = CGRect(
            x: point.x, y: point.y,
            width: layout.panelWidth,
            height: layout.panelHeight)

        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(
            CGPath(
                roundedRect: rect, cornerWidth: Metrics.cornerRadius,
                cornerHeight: Metrics.cornerRadius, transform: nil))
        context.setFillColor(palette.codeBackground)
        context.fillPath()

        // The same hairline a code panel carries. A block that did not render
        // is still a block, and a tinted rectangle with no edge reads as a
        // rendering artefact rather than as part of the document.
        let inset = rect.insetBy(dx: 0.5, dy: 0.5)
        context.addPath(
            CGPath(
                roundedRect: inset, cornerWidth: Metrics.cornerRadius,
                cornerHeight: Metrics.cornerRadius, transform: nil))
        context.setStrokeColor(palette.codeBorder)
        context.setLineWidth(1)
        context.strokePath()

        guard
            let attributed = Self.makeFailureAttributedString(
                text: layout.text, font: palette.failureFont, color: palette.secondaryColor)
        else { return }

        let textRect = CGRect(
            x: rect.minX + layout.textOrigin.x,
            y: rect.minY + layout.textOrigin.y,
            width: layout.textWidth,
            height: layout.textHeight + 2)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let framePath = CGPath(
            rect: CGRect(x: 0, y: 0, width: textRect.width, height: textRect.height),
            transform: nil)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0), framePath, nil)

        context.textMatrix = .identity
        context.translateBy(x: textRect.minX, y: textRect.maxY)
        context.scaleBy(x: 1, y: -1)
        CTFrameDraw(frame, context)
    }

    /// Draws a checkbox where the `- [ ]` used to be.
    ///
    /// The marker text is collapsed and the paragraph indented to leave room
    /// for this, so the box sits in the gutter and the item's text starts
    /// after it.
    ///
    /// `point` arrives as `(0, 0)` with the context already translated to the
    /// fragment's origin — and TextKit does not put every fragment of one list
    /// in the same place. Measured on a two-item task list, the first item's
    /// fragment sits at the paragraph's 45pt indent and the second at the
    /// container's edge. A fixed offset from `point` is therefore right for
    /// one item and paints over the first letter of the other, which is what
    /// it did. ``checkboxX(textIndent:indentCarriedByFragment:gutter:inset:)``
    /// takes back out whatever the fragment's own origin contributed, so both
    /// land in one column.
    private func drawCheckbox(checked: Bool, in context: CGContext, at point: CGPoint) {
        guard let palette, let localRect = checkboxRect else { return }
        let side = localRect.width
        let rect = localRect.offsetBy(dx: point.x, dy: point.y)
        context.saveGState()
        defer { context.restoreGState() }

        let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)

        if checked {
            context.addPath(path)
            context.setFillColor(palette.accent)
            context.fillPath()

            if let status = taskStatus, status != "x", status != "X",
                let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, side * 0.8, nil)
            {
                let glyph = measuredLine(text: String(status), font: font, kern: 0)
                context.setFillColor(palette.checkmark)
                context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                context.textPosition = CGPoint(
                    x: rect.midX - glyph.width / 2,
                    y: rect.midY + (glyph.ascent - glyph.descent) / 2)
                CTLineDraw(glyph.line, context)
                return
            }

            // A tick, drawn rather than set in a font: a glyph would depend on
            // which symbol font happens to be installed.
            context.setStrokeColor(palette.checkmark)
            context.setLineWidth(1.8)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.move(to: CGPoint(x: rect.minX + side * 0.24, y: rect.midY))
            context.addLine(to: CGPoint(x: rect.minX + side * 0.44, y: rect.maxY - side * 0.28))
            context.addLine(to: CGPoint(x: rect.maxX - side * 0.22, y: rect.minY + side * 0.28))
            context.strokePath()
        } else {
            context.addPath(path)
            context.setStrokeColor(palette.checkboxUncheckedBorder)
            context.setLineWidth(1.2)
            context.strokePath()
        }
    }
}

extension MarkdownLayoutFragment {
    /// Draws a table row's shading and its separating rule.
    ///
    /// When the row's source is collapsed this also draws the row's cells,
    /// each wrapped inside the column the grid solved for it. When it is not —
    /// the caret is in the table, so the Markdown is on screen to be edited —
    /// only the shading and the rule are drawn, and TextKit lays the pipes out
    /// as the ordinary text they are.
    private func drawTableRow(
        isHeader: Bool, isLast: Bool, in context: CGContext, at point: CGPoint
    ) {
        guard let palette else { return }
        let rect = decorationRect.offsetBy(dx: point.x, dy: point.y)

        context.saveGState()
        defer { context.restoreGState() }

        if isHeader {
            context.setFillColor(palette.tableHeader)
            context.fill(rect)
        }

        // A rule under every row but the last: a trailing line with nothing
        // below it reads as the table having lost a row.
        if !isLast {
            context.setStrokeColor(palette.tableBorder)
            context.setLineWidth(1)
            context.move(to: CGPoint(x: rect.minX, y: rect.maxY - 0.5))
            context.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - 0.5))
            context.strokePath()
        }

        guard let tableRow else { return }
        drawTableCells(tableRow, in: context, within: rect)
    }

    /// Paints each cell into the column the grid gave it.
    ///
    /// The cells are drawn from the row's leading text edge, which is the
    /// panel inset the styler reserved — the same inset a code block's text
    /// gets, so the first column's letters do not sit on the row's border.
    private func drawTableCells(
        _ row: TableRowLayout, in context: CGContext, within rect: CGRect
    ) {
        let origin = CGPoint(
            x: rect.minX + Metrics.panelInset,
            y: rect.minY + TableRowLayout.Metrics.verticalPadding)

        for (column, cell) in row.cells.enumerated() {
            let frame = row.grid.rect(forColumn: column, height: cell.height)
            guard frame.width > 0 else { continue }
            let at = CGPoint(x: origin.x + frame.minX, y: origin.y)

            if let palette {
                for pill in cell.pills {
                    let fill: CGColor
                    switch pill.kind {
                    case .code: fill = palette.inlineCodeFill
                    case .highlight: fill = palette.highlightFill
                    case .tag: fill = palette.tagFill
                    }
                    let placed = pill.rect.offsetBy(dx: at.x, dy: at.y)
                        .insetBy(dx: -Metrics.inlineCodePadding, dy: 0)
                    guard placed.width > 0, placed.height > 0 else { continue }
                    Self.fillPill(placed, colour: fill, in: context)
                }
                if let outline = palette.highlightOutline {
                    for pill in cell.pills where pill.kind == .highlight {
                        let placed = pill.rect.offsetBy(dx: at.x, dy: at.y)
                            .insetBy(dx: -Metrics.inlineCodePadding, dy: 0)
                        guard placed.width > 0, placed.height > 0 else { continue }
                        Self.strokePill(placed, colour: outline, in: context)
                    }
                }
            }

            cell.draw(in: context, at: at)
        }
    }

    /// Draws a README HTML fragment in place of its source.
    private func drawHTMLFlow(in context: CGContext, at point: CGPoint) {
        guard let htmlFlow else { return }
        htmlFlow.draw(
            in: context,
            at: CGPoint(
                x: point.x + Metrics.blockPadding,
                y: point.y + contentTop))
    }

    /// The href under `point`, in the same fragment-local space as ``control(at:)``.
    ///
    /// The layout's rects are measured from where ``drawHTMLFlow`` paints, which
    /// is `blockPadding` in and `contentTop` down — the collapsed source sits
    /// above the grid. Subtracting anything else hits the row above the link.
    func htmlFlowLink(at point: CGPoint) -> String? {
        guard let htmlFlow else { return nil }
        return htmlFlow.link(
            at: CGPoint(x: point.x - Metrics.blockPadding, y: point.y - contentTop))
    }

    /// Draws YAML/TOML frontmatter as a key/value card in place of its fence.
    private func drawFrontmatter(in context: CGContext, at point: CGPoint) {
        drawPanel(
            in: context, at: point, edge: .only,
            fill: palette?.codeBackground, border: palette?.codeBorder, bar: nil)
        guard let frontmatter else { return }
        let rect = decorationRect.offsetBy(dx: point.x, dy: point.y)
        frontmatter.draw(
            in: context,
            at: CGPoint(
                x: rect.minX + Metrics.panelInset,
                y: rect.minY + Metrics.blockPadding))
    }

    /// Draws a thematic break in place of its `---`.
    private func drawRule(in context: CGContext, at point: CGPoint) {
        let rect = decorationRect.offsetBy(dx: point.x, dy: point.y)
        let y = rect.midY
        context.saveGState()
        defer { context.restoreGState() }
        guard let color = palette?.ruleColor else { return }
        context.setStrokeColor(color)
        context.setLineWidth(1)
        context.move(to: CGPoint(x: rect.minX, y: y))
        context.addLine(to: CGPoint(x: rect.maxX, y: y))
        context.strokePath()
    }

    enum Metrics {
        static let blockPadding: CGFloat = 8
        /// Space between a code panel's edge and the code inside it. Owned
        /// here because both halves need it: the styler indents the text by
        /// it, and the panel places its language label against it.
        static let panelInset: CGFloat = 12
        static let cornerRadius: CGFloat = 6
        static let barWidth: CGFloat = 3
        /// Horizontal indent added per blockquote nesting level.
        static let quoteIndentStep: CGFloat = 16
        static let rulePadding: CGFloat = 6
        /// Minimum height for a single-line failure banner panel.
        static let minimumFailurePanelHeight: CGFloat = 28
        /// Floor for wrapped failure diagnostic text height.
        static let minimumFailureTextHeight: CGFloat = 14
        /// Minimum width before failure text wraps below the `Show source` chip
        /// instead of sitting beside it.
        static let minimumInlineFailureTextWidth: CGFloat = 100
        /// Inter-line spacing for wrapped failure diagnostic text.
        static let failureLineSpacing: CGFloat = 2
        static let checkboxSide: CGFloat = 13
        /// Leading gutter the checkbox sits in.
        static let checkboxInset: CGFloat = 2
        /// Space the styler reserves for the checkbox and its gap.
        static let checkboxGutter: CGFloat = 21
        /// Strip a block label occupies above the block's first line.
        static let labelHeight: CGFloat = 11
        /// Space between a chip's edge and the glyph inside it.
        static let controlGlyphInset: CGFloat = 3

        static func checkboxSide(scale: CGFloat) -> CGFloat {
            (checkboxSide * BlockControlLayout.clampedScale(scale)).rounded()
        }

        static func checkboxInset(scale: CGFloat) -> CGFloat {
            (checkboxInset * BlockControlLayout.clampedScale(scale)).rounded()
        }

        static func checkboxGutter(scale: CGFloat) -> CGFloat {
            (checkboxGutter * BlockControlLayout.clampedScale(scale)).rounded()
        }

        static func labelHeight(scale: CGFloat) -> CGFloat {
            (labelHeight * BlockControlLayout.clampedScale(scale)).rounded()
        }

        static func controlGlyphInset(scale: CGFloat) -> CGFloat {
            (controlGlyphInset * BlockControlLayout.clampedScale(scale)).rounded()
        }
        /// Gutter a list bullet or number is set in, ending just before the
        /// item's text. Narrower than the 16pt a list item is indented by, so
        /// it always fits inside the indent the styler already reserves.
        static let listMarkerGutter: CGFloat = 14
        /// Space between the marker and the text it introduces.
        static let listMarkerGap: CGFloat = 5
        /// Breathing room either side of an inline code run.
        static let inlineCodePadding: CGFloat = 3
        static let inlineCodeRadius: CGFloat = 4
        /// Outline of a highlight, in the appearances that draw one.
        static let highlightOutlineWidth: CGFloat = 1

        /// Height of the pill behind a run set in `font`.
        ///
        /// Derived from the type rather than from the line box: a line's
        /// height carries the paragraph's leading, and a pill that tall in a
        /// heading touches the line beneath it.
        static func inlineCodeHeight(for font: NSFont?) -> CGFloat {
            guard let font else { return 0 }
            return (font.ascender - font.descender).rounded() + inlineCodePadding * 2
        }
    }
}

extension EditorTheme {
    /// Background tint for a GFM alert.
    ///
    /// `nonisolated` because fragment drawing is: TextKit calls
    /// `draw(at:in:)` outside main-actor isolation, and these read only
    /// `NSColor` statics.
    public nonisolated func calloutBackground(_ kind: CalloutKind) -> NSColor {
        calloutAccent(kind).withAlphaComponent(SemanticPalette.calloutFillAlpha)
    }

    /// Accent colour for a GFM alert, resolved from the AA-verified semantic
    /// palette manifest across Light, Dark, and Increase Contrast appearances.
    public nonisolated func calloutAccent(_ kind: CalloutKind) -> NSColor {
        switch kind {
        case .note: SemanticPalette.calloutBlue
        case .tip: SemanticPalette.calloutGreen
        case .important: SemanticPalette.calloutPurple
        case .warning: SemanticPalette.calloutOrange
        case .caution: SemanticPalette.calloutRed
        // Obsidian's own palette for its built-in types.
        case .abstract: SemanticPalette.calloutTeal
        case .info, .todo: SemanticPalette.calloutBlue
        case .success: SemanticPalette.calloutGreen
        case .question: SemanticPalette.calloutYellow
        case .failure, .danger: SemanticPalette.calloutRed
        case .bug: SemanticPalette.calloutPink
        case .example: SemanticPalette.calloutIndigo
        case .quote: SemanticPalette.calloutGray
        }
    }
}
