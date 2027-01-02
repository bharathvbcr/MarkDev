//
//  MarkdownTextView.swift
//  MarkDevKit
//
//  The TextKit 2 writing surface.
//

@preconcurrency import AppKit

/// One change to the text, as the storage reports it.
///
/// `range` is where the new text sits *after* the change, `delta` how much
/// longer the document became, and `replacement` the text now occupying
/// `range`. Everything the incremental parser and the restyle scope need is
/// derivable from those three.
public struct TextEdit: Sendable, Equatable {
    public let range: NSRange
    public let delta: Int
    public let replacement: String

    public init(range: NSRange, delta: Int, replacement: String) {
        self.range = range
        self.delta = delta
        self.replacement = replacement
    }

    /// The range this edit replaced, in the pre-edit document's coordinates.
    public var replacedRange: NSRange {
        let (length, overflow) = range.length.subtractingReportingOverflow(delta)
        return NSRange(location: range.location, length: overflow ? 0 : max(0, length))
    }
}

/// Where the text has changed since the last parse that was applied, and by how
/// much, as one change however many edits it took.
struct UnparsedExtent: Equatable {
    /// What the edits touched, in the coordinates of the text as it is now.
    private(set) var range: NSRange
    private(set) var delta: Int

    init(_ edit: TextEdit) {
        range = edit.range
        delta = edit.delta
    }

    /// Adds an edit made to the text this already describes.
    mutating func add(_ edit: TextEdit) {
        let replaced = edit.replacedRange
        let end: Int
        if NSMaxRange(range) <= replaced.location {
            end = NSMaxRange(range)
        } else if NSMaxRange(range) >= NSMaxRange(replaced) {
            end = NSMaxRange(range) + edit.delta
        } else {
            end = NSMaxRange(edit.range)
        }
        let start = min(range.location, edit.range.location)
        range = NSRange(location: start, length: max(end, NSMaxRange(edit.range)) - start)
        delta += edit.delta
    }
}

/// A Markdown editor built on TextKit 2 with live preview.
///
/// The TextKit 2 object graph is assembled explicitly —
/// `NSTextContentStorage` → `NSTextLayoutManager` → `NSTextContainer` — and
/// handed to the designated initialiser, which is the supported way to get a
/// TextKit 2 stack in an `NSTextView` *subclass*.
///
/// Everything specific to live preview lives in three overrides:
/// `setSelectedRanges` (caret skips collapsed syntax), `didChangeText`
/// (reparse), and the typing-attribute fix-up. There is no parallel text
/// engine.
@MainActor
public final class MarkdownTextView: ScrollingTextView {
    #if !MARKDEV_QUICKLOOK
    /// Where a refused document is reported. Injectable for tests.
    public var diagnostics: DiagnosticsEmitter = .shared

    /// Privacy-safe failures from image paste and drop. The SwiftUI bridge
    /// routes this through the window's existing serialized transient alert.
    public var onAssetIngestionError: ((String) -> Void)?

    /// One actor owns every image created by paste and drop. Injectable so
    /// adversarial tests can isolate reservations without sharing global state.
    var documentAssetStore: DocumentAssetStore = .shared
    #endif

    /// Visual configuration. Setting it restyles.
    public var theme: EditorTheme = .standard {
        didSet {
            // A formula is typeset at a size and an ink taken from the theme,
            // and both are in the render cache's key — so what was warmed
            // belongs to the theme just replaced. Forgotten rather than
            // re-queued here: `restyle` leads to a draw, and the draw asks.
            #if !MARKDEV_QUICKLOOK
            warmedGeometry = nil
            #endif
            // The palette is captured from the theme (colours, and the marker
            // fonts sized from `bodyFont`), so it is recaptured whole. TextKit
            // reuses fragments across a restyle, which is why this must go
            // through the shared store: handing out copies reaches only what
            // an enumeration happens to find.
            paletteStore.replace(makePalette())
            reresolveRenderedContentInView()
            restyle()
            needsDisplay = true
        }
    }

    #if MARKDEV_QUICKLOOK
    /// Quick Look is a compile-time read-only surface. There is deliberately
    /// no setter that can turn the extension's renderer back into an editor.
    public private(set) var mode: EditorMode = .reading
    #else
    /// How much syntax is shown. Setting it restyles.
    public var mode: EditorMode = .livePreview {
        didSet {
            // Reading mode is genuinely read-only, which is also what lets a
            // plain click follow a wikilink: an editable text view treats a
            // click on a link as "put the caret here" instead.
            isEditable = mode != .reading
            // The cache belongs to the mode that was just left; carrying it
            // into the new one would have the next caret move compare against
            // a set answering a different question.
            refreshRevealedBlocks()
            restyle()
        }
    }
    #endif

    /// The most recent parse. Read-only to callers; the outline, backlinks
    /// panel, and inspector all read from here rather than reparsing.
    public private(set) var parsed: ParsedDocument = .empty {
        didSet {
            listItems = parsed.blocks.filter { $0.kind == .listItem }
            listItemLevels = Self.nestingLevels(of: listItems)
            tableBlocks = parsed.tables
            #if !MARKDEV_QUICKLOOK
            codeBlocks = parsed.blocks.filter { Self.holdsCode($0.kind) }
            #endif
            // The solved grids describe the previous parse's offsets, so they
            // go; the styled cells are keyed on their own source and stay.
            tableLayout.invalidate()
            // Resolved here, not per fragment and not per styling pass, so the
            // collapse and the drawing are handed *the same* answer — see
            // ``RenderedBlocks``. Both assignments to `parsed` happen after the
            // storage already holds the matching text, which is what makes
            // reading it here safe.
            renderedBlocks = RenderedBlocks(
                document: parsed, text: textStorage?.string as NSString?)
            invalidateAccessibilityIndex()
        }
    }

    /// Keyboard focus manager for interactive elements indexed in
    /// ``accessibilityIndex``.
    public let focusManager = DocumentFocusManager()

    private var cachedAccessibilityIndex: DocumentAccessibilityIndex = .empty
    private var accessibilityIndexDirty = true
    private var cachedAccessibilityElements: [DocumentAccessibilityElement]?
    /// The failed blocks ``cachedAccessibilityIndex`` offers Show source for.
    private var indexedFailedBlocks: Set<Int> = []

    private var isQuickLookSurface: Bool {
        #if MARKDEV_QUICKLOOK
        return true
        #else
        return false
        #endif
    }

    /// The semantic accessibility index for the current document state.
    /// Rebuilt lazily on demand after parse or restyle changes so typing
    /// latency in large Markdown files does not regress.
    public var accessibilityIndex: DocumentAccessibilityIndex {
        if accessibilityIndexDirty {
            indexedFailedBlocks = failedBlockStarts()
            cachedAccessibilityIndex = DocumentAccessibilityIndex(
                document: parsed,
                rendered: renderedBlocks,
                text: textStorage?.string as NSString?,
                mode: mode,
                hidden: hiddenRanges,
                toggledCallouts: toggledCallouts,
                toggledFailedBlocks: toggledFailedBlocks,
                failedBlocks: indexedFailedBlocks,
                isQuickLook: isQuickLookSurface)
            accessibilityIndexDirty = false
            cachedAccessibilityElements = nil
            focusManager.reconcile(with: cachedAccessibilityIndex)
        }
        return cachedAccessibilityIndex
    }

    private func invalidateAccessibilityIndex() {
        accessibilityIndexDirty = true
        cachedAccessibilityElements = nil
    }

    /// Where the blocks now drawing a failure banner with a Show source chip
    /// start. Read from the chips on screen, so VoiceOver is offered exactly
    /// what is drawn; a render that has not run yet has not failed.
    private func failedBlockStarts() -> Set<Int> {
        #if MARKDEV_QUICKLOOK
        return []
        #else
        guard let manager = textLayoutManager else { return [] }
        var starts: Set<Int> = []
        for candidate in controlFragments.allObjects where candidate.offersSourceToggle {
            // The fragment now in the candidate's place: a restyle replaces
            // fragments, and the table still holds the retired ones.
            guard let location = candidate.textElement?.elementRange?.location,
                let current = manager.textLayoutFragment(for: location)
                    as? MarkdownLayoutFragment,
                current.offersSourceToggle, !current.sourceToggleShowingSource,
                let range = characterRange(of: current),
                let entry = renderedBlocks.entry(overlapping: range)
            else { continue }
            starts.insert(entry.range.location)
        }
        return starts
        #endif
    }

    #if !MARKDEV_QUICKLOOK
    /// Rebuilds the accessibility index when a render lands and changes which
    /// chip a block offers. Layout and the raster lane both finish after the
    /// restyle that last invalidated it.
    private func noteSourceOffer(_ offered: Bool, at range: NSRange) {
        guard !accessibilityIndexDirty,
            let entry = renderedBlocks.entry(overlapping: range),
            indexedFailedBlocks.contains(entry.range.location) != offered
        else { return }
        invalidateAccessibilityIndex()
        scheduleAccessibilityLayoutNotification()
    }
    #endif

    /// The parse's tables, in document order.
    ///
    /// Mirrored from ``ParsedDocument/tables``, which builds it per parse;
    /// kept here because `reresolveTableFragments` asks "are there any" before
    /// walking fragments.
    private var tableBlocks: [BlockDescriptor] = []

    /// The parse's code-like blocks, in document order.
    ///
    /// Kept for the reason ``tableBlocks`` and ``listItems`` are: the layout
    /// delegate asks "which block is this fence" once per code panel, and
    /// scanning every block to answer it is the quadratic this codebase has
    /// already paid for four times — most recently at 8.2 seconds of a single
    /// keystroke. None of these kinds nests inside another, so the array is
    /// disjoint as well as sorted, and can be searched.
    private var codeBlocks: [BlockDescriptor] = []

    /// The blocks drawn as content — a formula, a diagram, an image — instead
    /// of as their own source. Rebuilt with each parse.
    private(set) var renderedBlocks: RenderedBlocks = .none

    #if !MARKDEV_QUICKLOOK
    /// The geometry the last warm was asked for.
    ///
    /// Everything in the render cache's key that is not the block itself: a
    /// warm made at another width or appearance would be a cache full of
    /// entries nothing goes on to read.
    private struct PrefetchGeometry: Equatable {
        let width: CGFloat
        let dark: Bool
        let directory: URL?
    }

    private var warmedGeometry: PrefetchGeometry?

    /// What the last warm was asked to render.
    ///
    /// Kept so that a keystroke which leaves the document's pictures alone —
    /// which is nearly every keystroke — re-queues nothing. Comparing
    /// ``renderedBlocks`` instead would re-warm a document whenever anything
    /// *moved*, since its entries carry ranges, and typing at the top of a
    /// note shifts every one of them.
    private var warmedContents: [RenderedBlock] = []

    /// Where this view's warm requests go.
    ///
    /// The shared prefetcher, because the cache it fills is shared and two
    /// panes warming against separate budgets would between them exceed the
    /// one budget there is. Injectable so a test can watch what a view asks
    /// for without competing with every other test for it.
    public var contentPrefetcher: ContentPrefetcher = .shared

    /// Stable queue ownership for this mounted editor. Sharing the renderer
    /// does not make replacement or cancellation global: a second split must
    /// keep warming when this view changes documents or is dismantled.
    private(set) var contentPrefetchOwner = ContentPrefetcher.Owner()
    #endif

    /// The parse's list items, in document order.
    ///
    /// Kept because the layout delegate asks "does an item start on this line"
    /// once per fragment, and TextKit builds a fragment per line: scanning
    /// every block to answer it is the quadratic this codebase has already
    /// paid for three times over — see the marker and span indices in
    /// ``MarkdownStyler``. Blocks arrive in open order, so this is sorted by
    /// start offset and can be searched.
    private var listItems: [BlockDescriptor] = []
    /// How many list items enclose each entry of ``listItems``, in step with it.
    ///
    /// The bullet a level gets cannot be read off `depth`, which counts *every*
    /// ancestor block: a blockquote adds one, so a first-level list inside a
    /// quote asked for the second-level glyph. Items arrive in document order
    /// and nest properly, so one sweep with a stack of open ends answers it —
    /// the same shape `tableBlocks` uses, and for the same reason a per-item
    /// scan of the array would be the quadratic this codebase has paid for
    /// four times already.
    private var listItemLevels: [Int] = []

    /// Called after every reparse, for observers such as the outline view.
    public var onParse: ((ParsedDocument) -> Void)?

    /// Called with a `[[wikilink]]` target when one is clicked.
    public var onFollowWikiLink: ((String) -> Void)?

    /// Called with a relative Markdown / `file:` destination when one is clicked.
    ///
    /// Always invoked (even when nil handlers are wired) from the click path
    /// so Peek and Quick Look swallow the event instead of handing a
    /// scheme-less URL to Launch Services.
    public var onFollowDocumentLink: ((String) -> Void)?

    /// Called when the selection changes, passing word and character counts of the selection.
    public var onSelectionStatsChanged: ((Int, Int) -> Void)?

    /// Called when hovering over a link, passing the link's target or nil when unhovered.
    public var onHoveredLinkChanged: ((String?) -> Void)?

    /// The base unscaled editor theme.
    public private(set) var baseTheme: EditorTheme = .standard

    private var _zoomFactor: CGFloat = 1.0

    /// The current zoom scaling factor, clamped to `0.6...3.0`.
    public var zoomFactor: CGFloat {
        get { _zoomFactor }
        set {
            let clamped = newValue.isFinite ? min(max(newValue, 0.6), 3.0) : 1.0
            guard clamped != _zoomFactor else { return }
            _zoomFactor = clamped
            theme = baseTheme.scaled(by: clamped)
        }
    }

    /// Sets the base theme and applies the current zoom level.
    public func setBaseTheme(_ newTheme: EditorTheme) {
        baseTheme = newTheme
        theme = _zoomFactor == 1.0 ? newTheme : newTheme.scaled(by: _zoomFactor)
    }

    /// Sets both the base theme and zoom level in a single restyle pass.
    public func setBaseTheme(_ newTheme: EditorTheme, zoomFactor newZoom: CGFloat) {
        baseTheme = newTheme
        _zoomFactor = newZoom.isFinite ? min(max(newZoom, 0.6), 3.0) : 1.0
        theme = _zoomFactor == 1.0 ? newTheme : newTheme.scaled(by: _zoomFactor)
    }

    /// Zooms in by 10%.
    public func zoomIn() {
        zoomFactor = min(((_zoomFactor + 0.1) * 100).rounded() / 100, 3.0)
    }

    /// Zooms out by 10%.
    public func zoomOut() {
        zoomFactor = max(((_zoomFactor - 0.1) * 100).rounded() / 100, 0.6)
    }

    /// Resets zoom to 100%.
    public func resetZoom() {
        zoomFactor = 1.0
    }

    /// Pixel scale to draw at while the view is in no window, for tests.
    ///
    /// Without it such a view takes the scale of the active display, and on a
    /// Mac with one Retina and one standard display that changes as soon as the
    /// reader clicks a window on the other. Two views of one document, made a
    /// second apart, then hold formulas of different pixel sizes.
    var windowlessScale: CGFloat?

    /// Directory the document lives in, for resolving relative image paths.
    ///
    /// Setting it re-renders, since every embedded image resolves against it.
    public var documentDirectory: URL? {
        didSet {
            guard documentDirectory != oldValue else { return }
            #if !MARKDEV_QUICKLOOK
            invalidateAssetIngestion()
            #endif
            textLayoutManager?.invalidateLayout(for: textLayoutManager!.documentRange)
            prefetchRenderedContent()
        }
    }

    /// Root folder of the workspace or vault, used for bounded `.obsidian`
    /// dialect detection when ``dialectPolicy`` is `.autoDetectVault`.
    public var vaultRoot: URL? {
        didSet {
            guard vaultRoot != oldValue else { return }
            refreshDialectIfNeeded()
        }
    }

    /// Dialect policy controlling which non-GFM Markdown extensions are active.
    public var dialectPolicy: MarkdownDialectPolicy = .obsidianVault {
        didSet {
            guard dialectPolicy != oldValue else { return }
            refreshDialectIfNeeded()
        }
    }

    /// Effective syntax extensions resolved from ``dialectPolicy`` and ``vaultRoot``.
    ///
    /// Resolved when either of those changes and held, never per parse:
    /// `.autoDetectVault` resolves by asking the filesystem whether the root
    /// holds `.obsidian`, and every full reparse runs on the main actor — on a
    /// network volume or iCloud Drive that is a stat per keystroke that can
    /// stall the window.
    public private(set) var resolvedSyntaxExtensions: MarkdownSyntaxExtensions =
        MarkdownDialectPolicy.obsidianVault.resolve(vaultRoot: nil)

    private func refreshDialectIfNeeded() {
        resolvedSyntaxExtensions = dialectPolicy.resolve(vaultRoot: vaultRoot)
        let target = resolvedSyntaxExtensions
        guard target != document.extensions else { return }
        #if !MARKDEV_QUICKLOOK
        cancelPendingParse()
        #endif
        let current = markdown
        guard document.rebuild(from: current, extensions: target) else { return }
        parsed = document.parsed
        if !current.isEmpty {
            toggledFailedBlocks.removeAll()
            refreshRevealedBlocks()
            restyle()
            prefetchRenderedContent()
            onParse?(parsed)
        }
    }

    #if !MARKDEV_QUICKLOOK
    /// Called when this view takes the keyboard.
    ///
    /// The writing tools act on "the editor you are working in", and with
    /// split panes that is a question only the responder chain can answer.
    public var onFocus: (() -> Void)?

    /// Mistakes found by the last proofreading pass, underlined in place.
    ///
    /// Assigning a set clamps it to the current document: a set that belongs
    /// to a different document is dropped rather than drawn at whatever
    /// offsets it happens to hold.
    public var issues: ProofreadingIssues {
        get { storedIssues }
        set {
            let clamped = newValue.clamped(toLength: textStorage?.length ?? 0)
            guard clamped != storedIssues else { return }
            storedIssues = clamped
            restyle()
            // Observers are told from here as well as from `didChangeText`,
            // because a proofreading pass writes findings straight in without
            // touching the text. There is no input binding for issues, so
            // this cannot loop back on itself.
            onIssues?(clamped)
        }
    }

    /// Called when an edit moves or invalidates the proofreading issues, so
    /// the panel listing them stays in step with the underlines.
    public var onIssues: ((ProofreadingIssues) -> Void)?

    private var storedIssues: ProofreadingIssues = .none
    #endif

    /// Currently collapsed ranges.
    ///
    /// Readable rather than private so tests can assert against what the view
    /// actually collapsed. Recomputing it in a test is a second implementation
    /// of the one question the editor and the renderer must agree on.
    private(set) var hiddenRanges: HiddenRanges = .none

    /// The width the laid-out tables were last solved for.
    private var lastTableWidth: CGFloat = 0

    /// Monotonic generation bumped whenever the target layout width changes
    /// beyond the half-point tolerance. Fragments stamp this when solved so
    /// off-screen fragments re-resolve lazily on scroll or draw.
    private(set) var widthGeneration: UInt64 = 1

    /// Quantised column width the inline-formula attachments were rendered
    /// against. Unlike prose glyphs, an attachment owns its width, so a pane
    /// resize must replace it when the available column crosses a cache bucket.
    private var lastInlineMathWidth: CGFloat = 0

    /// Ranges whose inline math has already been resolved for the current
    /// ``lastInlineMathWidth``. Cleared whenever the width changes so
    /// off-screen formulas update lazily on scroll.
    private var resolvedInlineMathRanges = IndexSet()

    /// Diagnostic counters for tests verifying viewport-scoped resize work.
    private(set) var lastResizeResolvedFragmentCount: Int = 0
    private(set) var lastResizeInvalidatedDocumentRange: Bool = false

    /// Solved table grids, kept across layout passes.
    ///
    /// The delegate asks for one per row fragment — several times for one
    /// table, and again on every resize — so the styling of each cell and the
    /// solving of each grid are both cached here rather than redone per row.
    let tableLayout = TableLayoutResolver()

    /// Which blocks are revealed *because the caret is in them*, cached so
    /// caret movement only restyles when the answer actually changes. Without
    /// this, every arrow key would restyle the whole document.
    ///
    /// Empty in the modes where reveal does not follow the caret — source
    /// reveals every block, reading none — because there the answer is a
    /// constant of the mode and there is nothing for a cache to notice
    /// changing. See ``RevealPolicy/revealFollowsCaret(_:)``.
    private var revealedBlocks: Set<Int> = []

    #if !MARKDEV_QUICKLOOK
    /// The fragment line whose code block was last copied, so its chip can
    /// show a tick — and can still show it after a relayout.
    var confirmedCopyLine: NSRange?

    /// The fragment currently drawing that tick.
    ///
    /// Held as well as the line because the tick is state on the *fragment*,
    /// and clearing `confirmedCopyLine` alone does not repaint anything: only
    /// a fragment that is rebuilt afterwards re-reads it. Without this, copying
    /// a second block left the first one ticked for as long as its fragment
    /// survived — two chips claiming to hold the pasteboard, one of them
    /// lying.
    weak var confirmedCopyFragment: MarkdownLayoutFragment?

    /// Takes the tick away again.
    var copyConfirmation: Task<Void, Never>?

    /// How long the copy chip confirms for. Long enough to be seen after the
    /// eye has moved on, short enough that it is gone before the reader
    /// wonders whether the control is stuck.
    static let copyConfirmationSeconds: Double = 1.6

    /// The chip under the pointer, and the fragment drawing it.
    var hoveredControl: BlockControl?
    weak var hoveredControlFragment: MarkdownLayoutFragment?
    #endif

    /// The palette every fragment of this view draws with, and the generation
    /// its rendered content was resolved under.
    ///
    /// One instance for the view's whole life; replaced in place on an
    /// appearance or theme change. See ``BlockDecorationPaletteStore``.
    let paletteStore = BlockDecorationPaletteStore()

    #if !MARKDEV_QUICKLOOK
    /// Tracks the pointer for the hover state above.
    var controlTracking: NSTrackingArea?

    /// The fragments currently drawing a chip, and the only thing hit-testing
    /// looks through.
    ///
    /// Weak, because TextKit owns fragment lifetime: a line that is rebuilt or
    /// dropped takes its entry with it, so this never holds a fragment the
    /// layout has finished with, and never needs sweeping.
    let controlFragments = NSHashTable<MarkdownLayoutFragment>.weakObjects()

    /// Fragments drawing an HTML flow that has at least one href.
    ///
    /// Separate from ``controlFragments``: that set is chips, and a project
    /// table has no zoom chip — its picture is one cell of many, so
    /// `primaryImage` stays nil and the fragment would never be registered.
    /// Hit-testing still cannot ask `textLayoutFragment(for:)`: the usage
    /// bounds lag after an edit, and a link below that edge would be drawn
    /// and dead.
    let htmlFlowFragments = NSHashTable<MarkdownLayoutFragment>.weakObjects()

    /// Set while the pointer is over an HTML href the current mode would open.
    var hoveredHTMLFlowLink = false
    #endif

    /// Guards against reentrant styling.
    private var isStyling = false

    /// Coalesces `.layoutChanged` accessibility notifications to once per turn.
    private var accessibilityLayoutNotificationScheduled = false

    /// Non-nil when the document hit a hard parser limit (or NUL byte) and the
    /// editor is displaying editable monospace plain text until resolved.
    public private(set) var fallbackError: ParseError?

    /// Whether the editor is currently in plain-text fallback mode.
    public var isInPlainTextFallback: Bool { fallbackError != nil }

    /// Whether ``setMarkdown(_:)`` should open valid UTF-8 documents (≤ 16 MiB)
    /// that hit hard parser limits in plain-text fallback mode instead of
    /// refusing them. Disabled by read-only preview surfaces like Quick Look.
    var allowsPlainTextFallback: Bool = {
        #if MARKDEV_QUICKLOOK
            return false
        #else
            return true
        #endif
    }()

    /// Called whenever plain-text fallback mode is entered, updated, or cleared.
    public var onFallbackStateChanged: ((ParseError?) -> Void)?

    /// Why the most recent `setMarkdown(_:)` refused its document, or `nil`
    /// when it accepted one. A refusal past the byte limit and one the parser
    /// made are different facts, and the reader is told which.
    public private(set) var lastRefusal: ParseError?

    /// How long typing in plain-text fallback waits before the document is
    /// parsed again to see whether live preview can resume.
    ///
    /// The handle is gone in fallback, so every attempt is a full parse of up
    /// to 16 MiB; one per keystroke is the shape this editor has paid for
    /// before. Internal, for tests.
    static let fallbackRecoveryDelay: Duration = .milliseconds(250)

    /// The pending recovery parse, while typing in fallback has not paused.
    private var fallbackRecovery: Task<Void, Never>?

    private func setFallbackError(_ error: ParseError?) {
        let changed = fallbackError != error
        fallbackError = error
        if changed {
            onFallbackStateChanged?(error)
        }
    }

    /// Holds the parse across edits so unchanged structure is not reparsed.
    private var document = IncrementalDocument(text: "")

    #if !MARKDEV_QUICKLOOK
    /// Documents at or above this UTF-8 byte size offload heavy full rebuilds
    /// and structural reparses off `@MainActor` so large 10k-line notes open
    /// and respond without stalling the UI thread.
    public static let asyncReparseByteThreshold = 64 * 1024

    /// Monotonic generation counter incremented on every document replacement
    /// or reparse request so stale background parse results are discarded when
    /// newer edits arrive.
    private var parseGeneration: UInt64 = 0

    /// The currently running background parse task, if any.
    private var activeParseTask: Task<Void, Never>?

    /// Snapshot of an in-flight async parse so ``flushPendingParse()`` can
    /// settle deterministically for synchronous tests and benchmarks.
    private enum PendingParseRequest {
        typealias Edit = IncrementalDocument.QueuedParse<
            (outcome: IncrementalDocument.ApplyOutcome, snapshot: IncrementalDocument.Snapshot)
        >
        typealias Rebuild = IncrementalDocument.QueuedParse<
            (rebuilt: Bool, snapshot: IncrementalDocument.Snapshot)
        >

        case setMarkdown(Rebuild)
        case reparseEdit(
            Edit,
            changed: UnparsedExtent?,
            supersedes: Bool,
            previous: ParsedDocument,
            wasFallback: Bool)
        case reparseWhole(Rebuild, previous: ParsedDocument, wasFallback: Bool)
    }

    private var pendingParseRequest: PendingParseRequest?

    /// Set when something restyled while a parse was running. Its styling came
    /// from a parse older than the text and can be wrong anywhere, so the parse
    /// that is on its way restyles everything. Cleared by the restyle that does.
    private var restyledFromAnOldParse = false

    private func cancelPendingParse(bumpGeneration: Bool = true) {
        if bumpGeneration {
            parseGeneration &+= 1
        }
        activeParseTask?.cancel()
        activeParseTask = nil
        pendingParseRequest = nil
    }

    /// Synchronously completes any in-flight background parse so synchronous
    /// unit tests and `MarkDevBench` can observe settled parse/restyle state
    /// deterministically.
    public func flushPendingParse() {
        guard let pending = pendingParseRequest else { return }
        cancelPendingParse()
        switch pending {
        case .setMarkdown(let parse):
            let (rebuilt, snapshot) = parse.wait()
            finishAsyncSetMarkdown(rebuilt: rebuilt, snapshot: snapshot)
        case .reparseEdit(
            let parse, let changed, let supersedes, let previous, let wasFallback):
            let (outcome, snapshot) = parse.wait()
            finishReparse(
                outcome: outcome,
                parsedDocument: snapshot.parsed,
                previous: previous,
                wasFallback: wasFallback,
                changed: changed,
                supersedes: supersedes)
        case .reparseWhole(let parse, let previous, let wasFallback):
            let (rebuilt, snapshot) = parse.wait()
            let outcome: IncrementalDocument.ApplyOutcome
            if rebuilt {
                outcome = .reparsed
            } else {
                let error = snapshot.lastError ?? .invalidInput
                document.clear()
                outcome = .rejected(error)
            }
            finishReparse(
                outcome: outcome,
                parsedDocument: snapshot.parsed,
                previous: previous,
                wasFallback: wasFallback,
                changed: nil)
        }
    }

    /// Suspends until the currently scheduled off-`@MainActor` parse completes.
    public func waitForPendingParse() async {
        await activeParseTask?.value
    }
    #endif

    #if !MARKDEV_QUICKLOOK
    /// Set while ``setMarkdown(_:)`` swaps the whole document, so the change
    /// notifications it provokes do not each start their own reparse of text
    /// that is about to be parsed anyway.
    private var isReplacingDocument = false

    /// Every asynchronous import is tied to both the current document bytes
    /// and destination directory. Any unrelated mutation changes this token,
    /// cancels the task, and makes its eventual result stale.
    private var assetGeneration = UUID()
    private var activeAssetImportID: UUID?
    private var assetImportTask: Task<Void, Never>?
    private var isApplyingAssetTextMutation = false

    /// Tracks the exact just-inserted reference while its file is committing.
    /// Ordinary edits before it move the range; edits touching it invalidate
    /// rollback rather than risking deletion of user-authored text.
    private struct PendingAssetInsertion {
        let id: UUID
        var range: NSRange
        let markdown: String
    }

    private var pendingAssetInsertion: PendingAssetInsertion?

    /// The edit the text view announced through `shouldChangeText`, waiting
    /// for the `didChangeText` that applies it.
    private var announcedEdit: TextEdit?
    /// `NSTextStorage` may publish its editing notification on either side of
    /// `didChangeText`. Keep that notification's identity separately so a
    /// normal approved edit is never mistaken for an unannounced undo and its
    /// tracked asset range is not transformed twice.
    private var awaitingAnnouncedStorageChange = false

    /// UTF-8 size of the last accepted buffer and the post-edit value computed
    /// before AppKit mutates it. Keeping the running total makes the ordinary
    /// keystroke boundary proportional to the edit, not the whole document.
    private var acceptedUTF8ByteCount = 0
    private var announcedUTF8ByteCount: Int?

    /// A change the storage has made that no reparse has accounted for yet.
    /// Cleared by ``reparse(edit:)``; anything still here when the catch-up
    /// runs is a change that arrived without announcing itself.
    private var unparsedChange: PendingChange?

    /// A storage change waiting to be parsed, and how much is known about it.
    private enum PendingChange {
        /// An edit whose extent is known, so the restyle can be scoped.
        case scoped(TextEdit)
        /// A change whose reported range made no sense. Reparse everything
        /// rather than trust it.
        case whole
    }

    /// Whether a catch-up is already queued, so a burst of storage edits
    /// schedules one pass rather than one per edit.
    private var isCatchUpScheduled = false
    #endif

    // MARK: - Construction

    /// Builds a text view backed by a TextKit 2 stack.
    public static func make(theme: EditorTheme = .standard) -> MarkdownTextView {
        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)

        let container = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.textContainer = container

        let view = MarkdownTextView(frame: .zero, textContainer: container)
        view.baseTheme = theme
        view.theme = theme
        view.configure()
        // Set after `configure` so the delegate never sees a half-built view.
        layoutManager.delegate = view
        return view
    }

    private func configure() {
        isRichText = false
        isSelectable = true
        #if MARKDEV_QUICKLOOK
        // A preview target has no editor mode, undo stack, mutation observer,
        // pasteboard registration, or find/replace surface in its binary.
        isEditable = false
        allowsUndo = false
        isContinuousSpellCheckingEnabled = false
        usesFindBar = false
        isIncrementalSearchingEnabled = false
        #else
        isEditable = true
        allowsUndo = true
        isContinuousSpellCheckingEnabled = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        #endif
        // Markdown is plain text; letting AppKit substitute typographic
        // quotes and dashes would silently rewrite the file on disk.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false

        // Misspellings are marked as the reader writes. Grammar checking
        // deliberately stays off: it second-guesses constructions writers
        // choose on purpose, and unlike a misspelling there is rarely one
        // obvious right answer sitting in the suggestion menu. Code fences
        // are checked along with prose — AppKit exposes no per-range opt-out
        // — which is the bargain every writing app on this platform strikes;
        // a reader who minds selects the fence and learns ⌘; toggles it.
        // Find and replace over the document, using AppKit's own find bar
        // rather than a reimplementation. It searches text storage, which
        // still holds every collapsed syntax marker — so `**bold**` is
        // findable by its asterisks in live preview, exactly as it would be
        // in source mode. That is the same property that keeps ⌘C copying
        // real Markdown; see ``HiddenRanges``.
        // Resizing behaviour, sizing limits, and container growth all belong
        // to ``ScrollingTextView`` — setting any of them here would put a
        // second owner on the one contract that decides whether this view can
        // scroll at all.
        textContainerInset = theme.insets
        drawsBackground = false

        font = theme.bodyFont
        textColor = theme.textColor
        insertionPointColor = theme.accentColor
        // The styler colours wikilinks itself; without this AppKit would
        // repaint them its own blue-underlined default.
        linkTextAttributes = [:]

        #if !MARKDEV_QUICKLOOK
        registerForDraggedTypes([.fileURL, .png, .tiff])
        if let storage = textStorage {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(storageDidProcessEditing(_:)),
                name: NSTextStorage.didProcessEditingNotification,
                object: storage)
        }
        #endif
    }

    #if !MARKDEV_QUICKLOOK
    // MARK: - Drag and Drop / Paste Images

    private static let rawImagePasteboardTypes: [
        (type: NSPasteboard.PasteboardType, filenameExtension: String)
    ] = [
        (.png, "png"),
        (.tiff, "tiff"),
    ]

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if hasDraggableImages(sender) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if hasDraggableImages(sender) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        switch assetInputs(from: sender.draggingPasteboard, permitsRawImages: true) {
        case nil:
            return super.performDragOperation(sender)
        case .failure(let error):
            reportAssetIngestionError(error)
            return true
        case .success(let inputs):
            let point = convert(sender.draggingLocation, from: nil)
            let length = textStorage?.length ?? 0
            let insertion = min(max(characterIndexForInsertion(at: point), 0), length)
            beginAssetIngestion(
                inputs,
                replacing: NSRange(location: insertion, length: 0))
            return true
        }
    }

    private func hasDraggableImages(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        guard let items = pasteboard.pasteboardItems else { return false }
        if items.count > DocumentAssetStore.maximumItemCount {
            return pasteboard.availableType(
                from: [.fileURL, .png, .tiff]) != nil
        }
        for item in items {
            if let value = item.string(forType: .fileURL),
                let url = URL(string: value),
                BoundedRegularFileReader.hasLocalFileAuthority(url),
                DocumentAssetStore.supports(filenameExtension: url.pathExtension)
            {
                return true
            }
            if item.availableType(from: [.png, .tiff]) != nil { return true }
        }
        return false
    }

    public override func paste(_ sender: Any?) {
        switch assetInputs(from: .general, permitsRawImages: true) {
        case nil:
            super.paste(sender)
        case .failure(let error):
            reportAssetIngestionError(error)
        case .success(let inputs):
            beginAssetIngestion(inputs, replacing: selectedRange())
        }
    }

    /// Copies only a finite representation list out of AppKit. File bytes are
    /// opened later by the asset actor; raw pasteboard data has no descriptor
    /// API, so it is size-checked immediately after AppKit materialises it and
    /// before it crosses into validation.
    private func assetInputs(
        from pasteboard: NSPasteboard,
        permitsRawImages: Bool
    ) -> Result<[DocumentAssetInput], DocumentAssetError>? {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return nil }
        guard items.count <= DocumentAssetStore.maximumItemCount else {
            return pasteboard.availableType(from: [.fileURL, .png, .tiff]) == nil
                ? nil
                : .failure(
                    .tooManyItems(maximum: DocumentAssetStore.maximumItemCount))
        }

        var files: [DocumentAssetInput] = []
        files.reserveCapacity(items.count)
        for item in items {
            guard let value = item.string(forType: .fileURL),
                let url = URL(string: value),
                BoundedRegularFileReader.hasLocalFileAuthority(url),
                DocumentAssetStore.supports(filenameExtension: url.pathExtension)
            else { continue }
            files.append(.file(url))
        }
        if !files.isEmpty { return .success(files) }

        // Rich clipboard producers often include a textual fallback. Preserve
        // the user's established paste semantics in that case; raw image paste
        // is selected only when it is the sole useful representation.
        guard permitsRawImages, pasteboard.string(forType: .string) == nil else {
            return nil
        }

        var rawImages: [DocumentAssetInput] = []
        var batchBytes = 0
        rawImages.reserveCapacity(items.count)
        for item in items {
            guard let representation = Self.rawImagePasteboardTypes.first(where: {
                item.availableType(from: [$0.type]) != nil
            }) else { continue }
            guard let data = item.data(forType: representation.type) else {
                return .failure(.unsupportedImage)
            }
            guard data.count <= DocumentAssetStore.maximumInputBytes else {
                return .failure(
                    .inputTooLarge(maximumBytes: DocumentAssetStore.maximumInputBytes))
            }
            let (nextBytes, overflow) = batchBytes.addingReportingOverflow(data.count)
            guard !overflow, nextBytes <= DocumentAssetStore.maximumBatchBytes else {
                return .failure(
                    .batchTooLarge(maximumBytes: DocumentAssetStore.maximumBatchBytes))
            }
            batchBytes = nextBytes
            rawImages.append(
                .pasteboard(
                    data: data,
                    filenameExtension: representation.filenameExtension,
                    suggestedAlt: "Pasted image"))
        }
        return rawImages.isEmpty ? nil : .success(rawImages)
    }

    private func beginAssetIngestion(
        _ inputs: [DocumentAssetInput],
        replacing range: NSRange
    ) {
        guard isEditable else {
            reportAssetIngestionError(.editRefused)
            return
        }
        guard documentDirectory != nil else {
            reportAssetIngestionError(.unsavedDocument)
            return
        }
        guard assetImportTask == nil else {
            reportAssetIngestionError(.busy)
            return
        }
        guard let storage = textStorage, range.location >= 0, range.length >= 0 else {
            reportAssetIngestionError(.editRefused)
            return
        }
        let (rangeEnd, overflow) = range.location.addingReportingOverflow(range.length)
        guard !overflow, rangeEnd <= storage.length else {
            reportAssetIngestionError(.editRefused)
            return
        }

        let operationID = UUID()
        let generation = assetGeneration
        let directory = documentDirectory
        activeAssetImportID = operationID
        assetImportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performAssetIngestion(
                inputs,
                replacing: range,
                in: directory,
                generation: generation)
            self.finishAssetIngestion(operationID)
        }
    }

    private func performAssetIngestion(
        _ inputs: [DocumentAssetInput],
        replacing initialRange: NSRange,
        in directory: URL?,
        generation: UUID
    ) async {
        let batch: DocumentAssetStore.PreparedBatch
        do {
            batch = try await documentAssetStore.prepare(
                inputs,
                for: directory,
                generation: generation)
        } catch is CancellationError {
            return
        } catch let error as DocumentAssetError {
            reportAssetIngestionError(error)
            return
        } catch {
            reportAssetIngestionError(.writeFailed)
            return
        }

        guard !Task.isCancelled, assetGeneration == generation else {
            await documentAssetStore.discard(batch)
            reportAssetIngestionError(.staleInsertion)
            return
        }

        var insertionRange = initialRange
        for (index, asset) in batch.assets.enumerated() {
            guard !Task.isCancelled, assetGeneration == generation else {
                await documentAssetStore.discard(batch, startingAt: index)
                reportAssetIngestionError(.staleInsertion)
                return
            }

            let markdown = index == 0 ? asset.markdown : "\n" + asset.markdown
            guard shouldChangeText(in: insertionRange, replacementString: markdown) else {
                await documentAssetStore.discard(batch, startingAt: index)
                reportAssetIngestionError(.editRefused)
                return
            }

            let insertionID = applyAssetMarkdown(markdown, replacing: insertionRange)
            let insertedLength = (markdown as NSString).length
            insertionRange = NSRange(
                location: insertionRange.location + insertedLength,
                length: 0)

            do {
                try await documentAssetStore.commit(asset, from: batch)
                clearPendingAssetInsertion(insertionID)
            } catch is CancellationError {
                await documentAssetStore.discard(batch, startingAt: index + 1)
                reportAssetCommitFailure(.staleInsertion, insertionID: insertionID)
                return
            } catch let error as DocumentAssetError {
                await documentAssetStore.discard(batch, startingAt: index + 1)
                reportAssetCommitFailure(error, insertionID: insertionID)
                return
            } catch {
                await documentAssetStore.discard(batch, startingAt: index + 1)
                reportAssetCommitFailure(.writeFailed, insertionID: insertionID)
                return
            }
        }
    }

    private func applyAssetMarkdown(_ markdown: String, replacing range: NSRange) -> UUID {
        let identifier = UUID()
        isApplyingAssetTextMutation = true
        textStorage?.replaceCharacters(in: range, with: markdown)
        didChangeText()
        isApplyingAssetTextMutation = false

        let inserted = NSRange(
            location: range.location,
            length: (markdown as NSString).length)
        pendingAssetInsertion = PendingAssetInsertion(
            id: identifier,
            range: inserted,
            markdown: markdown)
        let caret = NSRange(location: NSMaxRange(inserted), length: 0)
        setSelectedRange(caret)
        scrollRangeToVisible(caret)
        return identifier
    }

    private func reportAssetCommitFailure(
        _ error: DocumentAssetError,
        insertionID: UUID
    ) {
        if error.shouldRollbackInsertion {
            let rolledBack = rollbackAssetMarkdown(insertionID)
            reportAssetIngestionError(rolledBack ? error : .rollbackUnsafe)
        } else {
            clearPendingAssetInsertion(insertionID)
            reportAssetIngestionError(error)
        }
    }

    private func rollbackAssetMarkdown(_ insertionID: UUID) -> Bool {
        guard let pending = pendingAssetInsertion, pending.id == insertionID,
            let storage = textStorage,
            pending.range.location >= 0, pending.range.length >= 0
        else { return false }
        let (end, overflow) = pending.range.location.addingReportingOverflow(
            pending.range.length)
        guard !overflow, end <= storage.length,
            (storage.string as NSString).substring(with: pending.range) == pending.markdown
        else {
            pendingAssetInsertion = nil
            return false
        }

        pendingAssetInsertion = nil
        isApplyingAssetTextMutation = true
        defer { isApplyingAssetTextMutation = false }
        // The pane may have gone to reading mode since the paste, which would
        // refuse an edit that only takes back what the paste put in.
        let wasEditable = isEditable
        if !wasEditable { isEditable = true }
        defer { if !wasEditable { isEditable = false } }
        // Announced like any edit, so undo knows of it. Otherwise the paste
        // stays the last thing in the history, and undoing it removes whatever
        // text has moved into its place.
        guard shouldChangeText(in: pending.range, replacementString: "") else { return false }
        storage.replaceCharacters(in: pending.range, with: "")
        didChangeText()
        setSelectedRange(NSRange(location: pending.range.location, length: 0))
        return true
    }

    private func clearPendingAssetInsertion(_ insertionID: UUID) {
        guard pendingAssetInsertion?.id == insertionID else { return }
        pendingAssetInsertion = nil
    }

    private func adjustPendingAssetInsertion(
        for affectedRange: NSRange,
        replacementLength: Int
    ) {
        guard var pending = pendingAssetInsertion else { return }
        let oldEnd = NSMaxRange(affectedRange)
        let trackedEnd = NSMaxRange(pending.range)
        if oldEnd <= pending.range.location {
            let delta = replacementLength - affectedRange.length
            let (location, overflow) = pending.range.location.addingReportingOverflow(delta)
            guard !overflow, location >= 0 else {
                pendingAssetInsertion = nil
                return
            }
            pending.range.location = location
            pendingAssetInsertion = pending
        } else if affectedRange.location < trackedEnd {
            pendingAssetInsertion = nil
        }
    }

    private func invalidateAssetIngestion() {
        assetGeneration = UUID()
        assetImportTask?.cancel()
    }

    func cancelAssetIngestion() {
        invalidateAssetIngestion()
    }

    private func finishAssetIngestion(_ operationID: UUID) {
        guard activeAssetImportID == operationID else { return }
        activeAssetImportID = nil
        assetImportTask = nil
    }

    private func reportAssetIngestionError(_ error: DocumentAssetError) {
        onAssetIngestionError?(error.readerMessage)
    }
    #endif

    // MARK: - Content

    /// Replaces the document text and reparses from scratch.
    @discardableResult
    public func setMarkdown(_ markdown: String) -> Bool {
        guard let byteCount = MarkdownReadLimits.acceptedDocumentByteCount(markdown),
            let storage = textStorage
        else {
            #if !MARKDEV_QUICKLOOK
            diagnostics.emit(
                severity: .error,
                subsystem: .editor,
                code: .editorDocumentRejected,
                operationID: DiagnosticOperationID(),
                metadata: DiagnosticMetadata([
                    .byteCount: .integer(Int64(clamping: markdown.utf8.count))
                ]))
            #endif
            lastRefusal = textStorage == nil ? .invalidInput : .sourceTooLarge
            return false
        }

        #if !MARKDEV_QUICKLOOK
        cancelPendingParse()
        let shouldParseAsync =
            allowsPlainTextFallback && byteCount >= Self.asyncReparseByteThreshold
        if shouldParseAsync {
            lastRefusal = nil
            fallbackRecovery?.cancel()
            fallbackRecovery = nil
            invalidateAssetIngestion()
            pendingAssetInsertion = nil
            isReplacingDocument = true
            defer { isReplacingDocument = false }
            announcedEdit = nil
            awaitingAnnouncedStorageChange = false
            announcedUTF8ByteCount = nil
            acceptedUTF8ByteCount = byteCount
            unparsedChange = nil
            storage.setAttributedString(NSAttributedString(string: markdown))
            if !storedIssues.isEmpty {
                storedIssues = .none
                onIssues?(storedIssues)
            }
            clearCopyConfirmation()
            contentPrefetcher.cancel(owner: contentPrefetchOwner)
            warmedGeometry = nil
            warmedContents = []
            setFallbackError(nil)
            parsed = .empty
            toggledFailedBlocks.removeAll()
            refreshRevealedBlocks()

            let generation = parseGeneration
            let parse = document.enqueueRebuild(
                from: markdown, extensions: resolvedSyntaxExtensions)
            pendingParseRequest = .setMarkdown(parse)
            activeParseTask = Task { @MainActor [weak self] in
                let (rebuilt, snapshot) = await parse.value
                guard let self, !Task.isCancelled, self.parseGeneration == generation else {
                    return
                }
                self.activeParseTask = nil
                self.pendingParseRequest = nil
                self.finishAsyncSetMarkdown(rebuilt: rebuilt, snapshot: snapshot)
            }
            return true
        }
        #endif

        let rebuilt = document.rebuild(from: markdown, extensions: resolvedSyntaxExtensions)
        let parseFailure: ParseError?
        if rebuilt {
            parseFailure = nil
        } else {
            let error = document.lastError ?? .invalidInput
            guard allowsPlainTextFallback, error.supportsPlainTextFallback else {
                #if !MARKDEV_QUICKLOOK
                diagnostics.emit(
                    severity: .error,
                    subsystem: .editor,
                    code: .editorDocumentRejected,
                    operationID: DiagnosticOperationID(),
                    metadata: DiagnosticMetadata([
                        .byteCount: .integer(Int64(clamping: markdown.utf8.count))
                    ]))
                #endif
                lastRefusal = error
                return false
            }
            document.clear()
            parseFailure = error
        }
        lastRefusal = nil
        #if !MARKDEV_QUICKLOOK
        // A recovery attempt describes the document being replaced.
        fallbackRecovery?.cancel()
        fallbackRecovery = nil
        #endif

        #if !MARKDEV_QUICKLOOK
        invalidateAssetIngestion()
        pendingAssetInsertion = nil
        isReplacingDocument = true
        defer { isReplacingDocument = false }
        // Any edit still in flight described the document being replaced.
        announcedEdit = nil
        awaitingAnnouncedStorageChange = false
        announcedUTF8ByteCount = nil
        acceptedUTF8ByteCount = byteCount
        unparsedChange = nil
        #else
        // Keep the same bounded admission check in both products without
        // compiling the editor's incremental byte-accounting state here.
        _ = byteCount
        #endif
        storage.setAttributedString(NSAttributedString(string: markdown))
        #if !MARKDEV_QUICKLOOK
        // A wholesale replacement is a different document as far as the
        // proofreader is concerned; keeping the old offsets would underline
        // arbitrary words in the new text.
        if !storedIssues.isEmpty {
            storedIssues = .none
            onIssues?(storedIssues)
        }
        // And for the same reason a copy confirmation does not survive it: the
        // tick names a line of the document being replaced. Left set, it is
        // matched against the *new* document's offsets, and whatever fence
        // happens to sit there opens wearing a tick for a copy nobody made.
        clearCopyConfirmation()
        // The queue describes the document being replaced — including the
        // notes *it* linked to, which are no longer what the reader is one
        // click away from.
        contentPrefetcher.cancel(owner: contentPrefetchOwner)
        warmedGeometry = nil
        warmedContents = []
        #endif
        setFallbackError(parseFailure)
        parsed = parseFailure == nil ? document.parsed : .empty
        toggledFailedBlocks.removeAll()
        refreshRevealedBlocks()
        restyle()
        if parseFailure == nil {
            prefetchRenderedContent()
        }
        onParse?(parsed)
        return true
    }

    #if !MARKDEV_QUICKLOOK
    private func finishAsyncSetMarkdown(
        rebuilt: Bool,
        snapshot: IncrementalDocument.Snapshot
    ) {
        if rebuilt {
            setFallbackError(nil)
            parsed = snapshot.parsed
            toggledFailedBlocks.removeAll()
            refreshRevealedBlocks()
            restyle()
            prefetchRenderedContent()
            onParse?(parsed)
        } else {
            let error = snapshot.lastError ?? .invalidInput
            document.clear()
            setFallbackError(error)
            parsed = .empty
            toggledFailedBlocks.removeAll()
            refreshRevealedBlocks()
            restyle()
            onParse?(parsed)
        }
    }
    #endif

    /// The current document text.
    public var markdown: String {
        // Reads storage, not a rendering of it — collapsed syntax is still
        // present, so this round-trips exactly.
        textStorage?.string ?? ""
    }

    // MARK: - Parsing and styling

    /// Reparses and restyles.
    ///
    /// `edit`, when known, scopes the restyle to what the edit actually
    /// changed. Restyling the whole buffer per keystroke is O(document) and
    /// stalls typing in a long file.
    #if !MARKDEV_QUICKLOOK
    public func reparse(edit: TextEdit? = nil) {
        unparsedChange = nil
        let previous = parsed
        let wasFallback = isInPlainTextFallback
        let text = markdown

        // Typing while the document is still past a parser limit. The
        // incremental handle is gone, so asking the core again is a full
        // parse of the whole note — and a rejection would then restyle the
        // whole buffer. Style the edited line, and ask again once typing
        // pauses.
        if wasFallback, let edit {
            restyle(scope: plainTextScope(for: edit))
            scheduleFallbackRecovery()
            return
        }
        fallbackRecovery?.cancel()
        fallbackRecovery = nil

        // A parse still running is given up, but not what it was for: `previous`
        // is the parse from before *its* edit too. Measured from this edit alone,
        // every offset after the caret would disagree by the length of the lost
        // one, and a burst of letters would restyle the rest of the file.
        let hadPendingAsyncParse = activeParseTask != nil
        var changed = edit.map(UnparsedExtent.init)
        if let superseded = pendingParseRequest {
            if case .reparseEdit(_, var earlier?, _, _, _) = superseded, let edit {
                earlier.add(edit)
                changed = earlier
            } else {
                changed = nil
            }
        }
        cancelPendingParse()

        if let edit {
            let isLargeDocument = acceptedUTF8ByteCount >= Self.asyncReparseByteThreshold
            if isLargeDocument
                && (hadPendingAsyncParse || !isLikelyInertProseEdit(edit, in: text as NSString))
            {
                let generation = parseGeneration
                let parse = document.enqueueApply(
                    range: edit.replacedRange, replacement: edit.replacement, fullText: text)
                pendingParseRequest = .reparseEdit(
                    parse, changed: changed, supersedes: hadPendingAsyncParse,
                    previous: previous, wasFallback: wasFallback)
                activeParseTask = Task { @MainActor [weak self, changed] in
                    let (outcome, snapshot) = await parse.value
                    guard let self, !Task.isCancelled, self.parseGeneration == generation else {
                        return
                    }
                    self.activeParseTask = nil
                    self.pendingParseRequest = nil
                    self.finishReparse(
                        outcome: outcome,
                        parsedDocument: snapshot.parsed,
                        previous: previous,
                        wasFallback: wasFallback,
                        changed: changed,
                        supersedes: hadPendingAsyncParse)
                }
                return
            }

            let outcome = document.apply(
                range: edit.replacedRange, replacement: edit.replacement, fullText: text)
            finishReparse(
                outcome: outcome,
                parsedDocument: document.parsed,
                previous: previous,
                wasFallback: wasFallback,
                changed: changed,
                supersedes: hadPendingAsyncParse)
            return
        }

        if acceptedUTF8ByteCount >= Self.asyncReparseByteThreshold {
            let generation = parseGeneration
            let parse = document.enqueueRebuild(from: text, extensions: resolvedSyntaxExtensions)
            pendingParseRequest = .reparseWhole(
                parse, previous: previous, wasFallback: wasFallback)
            activeParseTask = Task { @MainActor [weak self] in
                let (rebuilt, snapshot) = await parse.value
                guard let self, !Task.isCancelled, self.parseGeneration == generation else {
                    return
                }
                self.activeParseTask = nil
                self.pendingParseRequest = nil
                let outcome: IncrementalDocument.ApplyOutcome
                if rebuilt {
                    outcome = .reparsed
                } else {
                    let error = snapshot.lastError ?? .invalidInput
                    self.document.clear()
                    outcome = .rejected(error)
                }
                self.finishReparse(
                    outcome: outcome,
                    parsedDocument: snapshot.parsed,
                    previous: previous,
                    wasFallback: wasFallback,
                    changed: nil)
            }
            return
        }

        let outcome: IncrementalDocument.ApplyOutcome
        if document.rebuild(from: text, extensions: resolvedSyntaxExtensions) {
            outcome = .reparsed
        } else {
            let error = document.lastError ?? .invalidInput
            document.clear()
            outcome = .rejected(error)
        }
        finishReparse(
            outcome: outcome,
            parsedDocument: document.parsed,
            previous: previous,
            wasFallback: wasFallback,
            changed: nil)
    }

    /// Cheap O(log B) pre-check matching the Rust core's `.shifted` fast path:
    /// pure inert insertions clear of the first 4 columns inside a plain
    /// paragraph stay synchronous with zero async overhead.
    private func isLikelyInertProseEdit(_ edit: TextEdit, in text: NSString) -> Bool {
        guard edit.replacedRange.length == 0,
            !edit.replacement.isEmpty,
            !parsed.blocks.isEmpty
        else { return false }

        for byte in edit.replacement.utf8 {
            switch byte {
            case 0x00, 0x0A, 0x0D, // NUL, LF, CR
                0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, // ! " # $ % & '
                0x28, 0x29, 0x2A, 0x2B, 0x2D, 0x2E, 0x2F, // ( ) * + - . /
                0x3A, 0x3C, 0x3D, 0x3E, 0x40, // : < = > @
                0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60, // [ \ ] ^ _ `
                0x7C, 0x7E: // | ~
                return false
            default:
                continue
            }
        }

        let loc = edit.range.location
        guard loc >= 4, loc <= text.length else { return false }
        for offset in 1...4 {
            let unit = text.character(at: loc - offset)
            if unit == 0x0A || unit == 0x0D {
                return false
            }
        }

        let target = edit.replacedRange.location
        var low = 0
        var high = parsed.blocks.count
        while low < high {
            let mid = low + (high - low) / 2
            if NSMaxRange(parsed.blocks[mid].range) <= target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < parsed.blocks.count else { return false }
        let block = parsed.blocks[low]
        return block.kind == .paragraph
            && block.range.location < target
            && NSMaxRange(block.range) > target
    }

    /// - Parameters:
    ///   - changed: how the text differs from the one `previous` describes, or
    ///     `nil` where that is not known.
    ///   - supersedes: whether an earlier edit's parse was given up for this one.
    ///     `outcome` is about the last edit alone.
    private func finishReparse(
        outcome: IncrementalDocument.ApplyOutcome,
        parsedDocument: ParsedDocument,
        previous: ParsedDocument,
        wasFallback: Bool,
        changed: UnparsedExtent?,
        supersedes: Bool = false
    ) {
        let delta = changed?.delta ?? 0
        let editedRange = changed?.range
        let onlyOffsetsMoved: Bool
        switch outcome {
        case .shifted:
            onlyOffsetsMoved = !supersedes
        case .reparsed:
            onlyOffsetsMoved = false
        case .rejected(let rejectionError):
            setFallbackError(rejectionError)
            guard !wasFallback else {
                // Still past a limit: the buffer is already plain text, and
                // the recovery attempt changed nothing on screen.
                return
            }
            parsed = .empty
            toggledFailedBlocks.removeAll()
            revealedBlocks = []
            restyle()
            onParse?(parsed)
            return
        }

        setFallbackError(nil)
        let renderedBefore = renderedBlocks
        parsed = parsedDocument
        if let editedRange, delta != 0 {
            toggledFailedBlocks = Self.shift(toggledFailedBlocks, by: delta, at: editedRange)
            toggledCallouts = Self.shift(toggledCallouts, by: delta, at: editedRange)
        }

        let followsCaret = RevealPolicy.revealFollowsCaret(mode)
        let indicesBefore = revealedBlocks
        if followsCaret { refreshRevealedBlocks() }

        var scope: NSRange? =
            wasFallback || restyledFromAnOldParse
            ? nil
            : incrementalScope(
                from: previous, to: parsed, renderedBefore: renderedBefore,
                edited: editedRange, delta: delta, onlyOffsetsMoved: onlyOffsetsMoved)

        // The blocks whose syntax appeared or disappeared join the scope. An
        // edit that moves the caret into another block changes how that block
        // is drawn without changing a single thing about the parse, so no
        // amount of comparing the two parses would find it.
        //
        // Only where reveal follows the caret. Source shows every block's
        // syntax and reading hides all of it, so there is nothing here for an
        // edit to change — and asking anyway is not free. The comparison is
        // between *ranges*, and a set holding every block hands it every block
        // range in the document: the pre-edit ranges are shifted to where
        // their text now sits, which disagrees with the new parse wherever the
        // edit lands on a block boundary, so typing at the head of a file made
        // the two arrays differ and unioned all of them into the scope. That
        // restyles the whole buffer and, worse, invalidates every layout
        // fragment in it. Measured on 10,000 lines of prose in source mode:
        // 14.5s for one keystroke, against 80ms for the same keystroke in live
        // preview, of which the styling was only ~200ms and the rest was
        // TextKit laying the file out again.
        //
        // Nor where the same blocks are revealed as before and none came or went.
        // A block typed into at its very end grows, and shifting its old range
        // cannot tell that from the text after it growing, so the ranges differ
        // for a caret that never left its cell — and a caret in a table reveals
        // all of it.
        let sameBlocksRevealed =
            previous.blocks.count == parsed.blocks.count && indicesBefore == revealedBlocks
        if followsCaret, !sameBlocksRevealed {
            let revealedBefore = revealedRanges(of: indicesBefore, in: previous)
                .map { shift($0, by: delta, at: editedRange) }
            let revealedAfter = revealedRanges(of: revealedBlocks, in: parsed)
            if scope != nil, revealedBefore != revealedAfter {
                for range in revealedBefore + revealedAfter {
                    scope = scope.map { NSUnionRange($0, range) }
                }
            }
        }

        restyle(scope: scope)
        prefetchRenderedContent()
        onParse?(parsed)
    }
    #endif

    /// Recomputes the cached reveal set for the current parse and selection,
    /// or empties it where reveal does not follow the caret.
    private func refreshRevealedBlocks() {
        revealedBlocks =
            RevealPolicy.revealFollowsCaret(mode)
            ? RevealPolicy.revealedBlocks(in: parsed, selection: selectedRange(), mode: mode)
            : []
    }

    #if !MARKDEV_QUICKLOOK
    /// The ranges of the blocks at `indices`, in document order.
    private func revealedRanges(of indices: Set<Int>, in document: ParsedDocument) -> [NSRange] {
        indices
            .filter { document.blocks.indices.contains($0) }
            .map { document.blocks[$0].range }
            .sorted { $0.location == $1.location ? $0.length < $1.length : $0.location < $1.location }
    }

    /// A pre-edit range in post-edit coordinates.
    ///
    /// Three cases, the same three the core's own shift uses: before the edit
    /// nothing moves, after it everything moves by `delta`, and across it only
    /// the end moves.
    private func shift(_ range: NSRange, by delta: Int, at edited: NSRange?) -> NSRange {
        guard let edited else { return range }
        let replacedEnd = edited.location + edited.length - delta
        if NSMaxRange(range) <= edited.location { return range }
        if range.location >= replacedEnd {
            return NSRange(location: max(0, range.location + delta), length: range.length)
        }
        return NSRange(location: range.location, length: max(0, range.length + delta))
    }

    /// Where blocks the reader toggled start after an edit. One the edit
    /// replaced the start of is forgotten.
    private static func shift(
        _ starts: Set<Int>, by delta: Int, at edited: NSRange
    ) -> Set<Int> {
        guard !starts.isEmpty else { return starts }
        let replacedEnd = edited.location + edited.length - delta
        return Set(
            starts.compactMap { location in
                if location < edited.location { return location }
                if location >= replacedEnd { return max(0, location + delta) }
                return nil
            })
    }

    /// The range worth restyling after an edit, or `nil` to restyle it all.
    ///
    /// Delegates to ``ParseDivergence``, which compares the two parses and
    /// answers where they stop agreeing. This replaces an earlier rule — *any*
    /// change in the sequence of block kinds forces a full restyle — which was
    /// correct but far too blunt. On a 10,000-line file, typing one character
    /// in front of a heading demotes it to a paragraph, and that single kind
    /// change cost a whole-document restyle of 922ms: the stall the user sees
    /// on their first keystroke.
    ///
    /// `onlyOffsetsMoved` is the core's own verdict that the edit could not
    /// have changed structure. It is a promise about spans and markers too, so
    /// comparing the blocks alone is enough — which is what keeps ordinary
    /// prose typing off the O(document) comparison entirely.
    ///
    /// Falls back to a full restyle when there is no edit to reason from, or
    /// when either parse has no blocks at all — an empty document on one side
    /// leaves nothing to line the two up by.
    private func incrementalScope(
        from previous: ParsedDocument,
        to current: ParsedDocument,
        renderedBefore: RenderedBlocks,
        edited: NSRange?,
        delta: Int,
        onlyOffsetsMoved: Bool
    ) -> NSRange? {
        guard let edited, !previous.blocks.isEmpty, !current.blocks.isEmpty else { return nil }
        let isEditing = hasKeyboardFocus
        return ParseDivergence.restyleScope(
            from: previous,
            to: current,
            renderedBefore: renderedBefore,
            renderedAfter: renderedBlocks,
            // As the restyle this scope is for will leave it. A table that was
            // drawn until now joins the scope whole afterwards, with every other
            // block whose syntax appears.
            showsSource: { [revealedBlocks, mode] index in
                mode == .source
                    || (mode == .livePreview && isEditing && revealedBlocks.contains(index))
            },
            edited: edited,
            delta: delta,
            documentLength: textStorage?.length ?? NSMaxRange(edited),
            depth: onlyOffsetsMoved ? .offsetsOnly : .reparsed
        )
    }
    #endif

    #if !MARKDEV_QUICKLOOK
    /// The lines an edit made in plain-text fallback touched, clamped to the
    /// buffer.
    private func plainTextScope(for edit: TextEdit) -> NSRange {
        let text = markdown as NSString
        let location = min(max(edit.range.location, 0), text.length)
        let length = min(max(edit.range.length, 0), text.length - location)
        return text.lineRange(for: NSRange(location: location, length: length))
    }

    /// Parses the whole document again once typing in fallback pauses.
    private func scheduleFallbackRecovery() {
        fallbackRecovery?.cancel()
        let delay = Self.fallbackRecoveryDelay
        fallbackRecovery = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                // Cancelled: a later keystroke or a new document owns recovery.
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.fallbackRecovery = nil
            self.reparse()
        }
    }
    #endif

    /// What the last restyle covered, or `nil` where it covered everything.
    ///
    /// Internal, for tests. "A keystroke restyles a block, not the file" is
    /// what every performance gate in this target is really asserting, and
    /// asking the editor directly answers it deterministically — a timing
    /// budget can only infer it, and infers it worst on a busy machine.
    public private(set) var lastRestyleScope: NSRange?

    /// Total number of restyle passes executed by this view.
    public private(set) var restyleCount: Int = 0

    /// Foldable callouts the reader has clicked open or shut, keyed by where
    /// the callout starts. A click flips the callout from how its `+`/`-`
    /// asked to start; clicking again restores it. View state only: nothing
    /// here is written to the note.
    private(set) var toggledCallouts: Set<Int> = []

    /// Failed rendered blocks the reader has clicked open to inspect their
    /// source, keyed by the block's starting offset. Clicking `Show source`
    /// reveals the native code panel; clicking `Hide source` collapses it back
    /// to the wrapped error banner. Ephemeral view state only: nothing here is
    /// written to the note.
    private(set) var toggledFailedBlocks: Set<Int> = []

    /// Reapplies attributes for the current parse and selection.
    private func restyle(scope: NSRange? = nil) {
        guard !isStyling, let storage = textStorage else { return }
        isStyling = true
        defer { isStyling = false }
        restyleCount += 1
        lastRestyleScope = scope
        #if !MARKDEV_QUICKLOOK
        if pendingParseRequest != nil {
            restyledFromAnOldParse = true
        } else if scope == nil {
            restyledFromAnOldParse = false
        }
        #endif

        if isInPlainTextFallback {
            hiddenRanges = .none
            invalidateAccessibilityIndex()
            // Scoped like every other restyle: entering or leaving fallback
            // passes `nil`, a keystroke inside it passes its own lines.
            let full = NSRange(location: 0, length: storage.length)
            let target = scope.map { NSIntersectionRange($0, full) } ?? full
            if target.length > 0 {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = theme.lineSpacing
                storage.beginEditing()
                storage.setAttributes(
                    [
                        .font: theme.monoFont,
                        .foregroundColor: theme.textColor,
                        .paragraphStyle: paragraph,
                    ],
                    range: target
                )
                storage.endEditing()
            }
            invalidateFragments(scope: scope.map { _ in target })
            #if !MARKDEV_QUICKLOOK
            repairTypingAttributes()
            #endif
            return
        }

        #if MARKDEV_QUICKLOOK
        let isEditing = false
        #else
        let isEditing = hasKeyboardFocus
        #endif
        hiddenRanges = HiddenRanges(
            document: parsed, selection: selectedRange(), mode: mode, isEditing: isEditing,
            rendered: renderedBlocks, text: storage.string as NSString,
            calloutToggles: toggledCallouts,
            failedBlockToggles: toggledFailedBlocks)
        invalidateAccessibilityIndex()
        // The styler grows the scope to whole lines and reports what it
        // actually wrote. Every layer below is scoped to *that*, not to
        // `scope`: the styler opens by clearing the range it settled on, so a
        // layer working from the narrower range leaves the difference erased —
        // and nothing comes back for it, because the next edit scopes itself
        // to where *it* landed. A fence one line off the scope lost its
        // tree-sitter colours this way and kept them lost, and a proofreading
        // underline a line above an edit went the same way.
        let written = MarkdownStyler.apply(
            document: parsed, hidden: hiddenRanges, to: storage, theme: theme, scope: scope)
        let touched = scope == nil ? nil : written
        if scope == nil {
            lastInlineMathWidth = renderContext.width
            resolvedInlineMathRanges =
                storage.length > 0 ? IndexSet(integersIn: 0..<storage.length) : IndexSet()
        } else if written.length > 0 {
            resolvedInlineMathRanges.insert(
                integersIn: written.location..<NSMaxRange(written))
        }
        applyInlineMathTypesetting(in: storage, scope: touched)
        // Semantic token colours must be the final foreground layer. The
        // base Markdown pass intentionally resets stale attributes first.
        applyCodeHighlighting(in: storage, scope: touched)
        #if !MARKDEV_QUICKLOOK
        applyProofreadingUnderlines(in: storage, scope: touched)
        #endif
        // After every attribute layer, not between two of them: this discards
        // cached layout fragments, and a fragment rebuilt before the
        // underlines land would draw the pre-proofread text.
        invalidateFragments(scope: touched)
        #if !MARKDEV_QUICKLOOK
        repairTypingAttributes()
        #endif
        scheduleAccessibilityLayoutNotification()
    }

    #if !MARKDEV_QUICKLOOK
    /// Underlines the mistakes the proofreader found.
    ///
    /// Last of the three attribute layers, for the same reason highlighting
    /// comes after the styler: `MarkdownStyler.apply` opens with
    /// `setAttributes`, which drops everything already in range. An underline
    /// applied before it simply is not there afterwards.
    ///
    /// `scope` must be the range the styler reported writing, for the reason
    /// ``applyCodeHighlighting(in:scope:)`` gives: the styler clears a wider
    /// range than it is asked for, and an underline inside the difference is
    /// gone for good if this pass does not reach it.
    private func applyProofreadingUnderlines(in storage: NSTextStorage, scope: NSRange?) {
        guard !storedIssues.isEmpty else { return }
        let full = NSRange(location: 0, length: storage.length)
        let target = scope ?? full

        for issue in storedIssues.issues {
            let range = NSIntersectionRange(issue.range, full)
            guard range.length > 0, NSIntersectionRange(range, target).length > 0 else { continue }
            storage.addAttribute(.underlineStyle, value: Self.issueUnderline, range: range)
            storage.addAttribute(.underlineColor, value: issue.kind.tint, range: range)
        }
    }
    #endif

    /// Replaces collapsed `$…$` source with one source-preserving attachment.
    ///
    /// The attributed string's characters are never replaced: the first
    /// composed character carries the attachment and the remaining source is
    /// shrunk like any other collapsed syntax. That keeps plain-text copy,
    /// undo, find, persistence, and caret offsets on the original Markdown.
    /// When the block is revealed the base styling pass removes the attachment
    /// and this method presents the formula as editable monospace source.
    private func applyInlineMathTypesetting(
        in storage: NSTextStorage, scope: NSRange?
    ) {
        InlineMathTypesetter.apply(
            document: parsed, hidden: hiddenRanges, to: storage, theme: theme,
            scope: scope, maxWidth: renderContext.width, ink: resolvedInk)
    }

    /// Re-rasterises inline formulae without reparsing or touching prose.
    private func refreshInlineMathTypesetting(scope: NSRange? = nil) {
        guard !isStyling, !parsed.inlineMathSpans.isEmpty, let storage = textStorage,
            storage.length > 0
        else {
            lastInlineMathWidth = renderContext.width
            return
        }
        let full = NSRange(location: 0, length: storage.length)
        let target = scope.map { NSIntersectionRange($0, full) } ?? full
        guard target.length > 0 else { return }

        isStyling = true
        storage.beginEditing()
        applyInlineMathTypesetting(in: storage, scope: target)
        #if !MARKDEV_QUICKLOOK
        // A previous renderer diagnostic may have owned the underline before
        // this refresh. Restore proofreading's later layer after removing it.
        applyProofreadingUnderlines(in: storage, scope: target)
        #endif
        storage.endEditing()
        isStyling = false
        resolvedInlineMathRanges.insert(integersIn: target.location..<NSMaxRange(target))
        invalidateFragments(scope: scope == nil ? nil : target)
    }

    /// Re-resolves inline math only for the currently visible viewport (or the
    /// whole buffer when detached from a scroll view), avoiding full-document
    /// invalidation on resize ticks and updating off-screen formulas lazily on
    /// scroll.
    private func resolveVisibleInlineMathForCurrentWidth() {
        guard !isStyling, !parsed.inlineMathSpans.isEmpty, let storage = textStorage,
            storage.length > 0
        else { return }
        let full = NSRange(location: 0, length: storage.length)
        let target: NSRange
        if effectiveViewportRect() != nil {
            guard let visible = visibleCharacterRange() else { return }
            target = NSIntersectionRange(visible, full)
        } else {
            target = full
        }
        guard target.length > 0 else { return }
        let targetRange = target.location..<NSMaxRange(target)
        guard !resolvedInlineMathRanges.contains(integersIn: targetRange) else { return }

        // Only touch storage and layout if at least one inline math span
        // actually intersects this viewport slice.
        let window = parsed.inlineMathSpanIndices(overlapping: target)
        resolvedInlineMathRanges.insert(integersIn: targetRange)
        guard !window.isEmpty else { return }

        isStyling = true
        storage.beginEditing()
        applyInlineMathTypesetting(in: storage, scope: target)
        #if !MARKDEV_QUICKLOOK
        applyProofreadingUnderlines(in: storage, scope: target)
        #endif
        storage.endEditing()
        isStyling = false
        invalidateFragments(scope: target)
    }

    /// Attachments have fixed geometry, so crossing a render-width bucket is
    /// the inline equivalent of re-solving a table's columns.
    private func resolveInlineMathIfWidthChanged() {
        let width = renderContext.width
        if abs(width - lastInlineMathWidth) > 0.5 {
            lastInlineMathWidth = width
            resolvedInlineMathRanges.removeAll()
            resolveVisibleInlineMathForCurrentWidth()
        } else if resolvedInlineMathRanges.isEmpty, !parsed.inlineMathSpans.isEmpty {
            resolveVisibleInlineMathForCurrentWidth()
        }
    }

    #if !MARKDEV_QUICKLOOK
    /// The dotted rule drawn under a mistake — the same shape macOS has used
    /// for spelling since long before this editor existed, so it needs no
    /// explaining.
    private static let issueUnderline = NSUnderlineStyle([.thick, .patternDot]).rawValue
    #endif

    /// Colours fenced code through the Rust tree-sitter core.
    ///
    /// Applied after the styler's own attributes so language colours win over
    /// the flat monospace treatment the block-level pass gives code.
    ///
    /// `scope` must be the range ``MarkdownStyler/apply(document:hidden:to:theme:scope:)``
    /// reported writing, not the one it was asked for — a block the styler
    /// cleared but this pass does not visit stays cleared for good.
    ///
    /// A block that is visited is recoloured whole, including the part of it
    /// lying outside `scope`. Those characters already carry these exact
    /// colours, so nothing drifts; the alternative is splitting a token across
    /// the scope edge and colouring half of it.
    private func applyCodeHighlighting(in storage: NSTextStorage, scope: NSRange?) {
        let full = NSRange(location: 0, length: storage.length)
        let target = scope ?? full
        let text = storage.string as NSString

        for block in parsed.codeBlocksOverlapping(target) where block.kind == .codeBlock {
            guard let language = block.info, !language.isEmpty else { continue }
            let range = NSIntersectionRange(block.range, full)
            guard range.length > 0, NSIntersectionRange(range, target).length > 0 else { continue }

            // The fence lines are syntax, not code; highlighting them would
            // colour the ``` as if it were part of the program.
            guard let body = CodeBlockSource.bodyRange(of: block, in: parsed, text: text)
            else { continue }
            let code = text.substring(with: body)

            for span in SyntaxHighlighter.shared.spans(language: language, code: code) {
                let absolute = NSRange(
                    location: body.location + span.range.location, length: span.range.length)
                guard absolute.location + absolute.length <= full.length else { continue }
                storage.addAttribute(
                    .foregroundColor, value: theme.color(for: span.kind), range: absolute)
            }
        }
    }

    /// Rebuilds layout fragments so their decoration matches the new parse.
    ///
    /// Attributes alone do not do it: block decoration lives on the fragment,
    /// which TextKit caches and happily reuses across a document change. The
    /// result is a fence still painted as prose, or a formula still showing
    /// its source, until something else forces a relayout.
    ///
    /// Scoped where possible — a structural edit passes `nil` and rebuilds
    /// everything, since that is exactly when distant blocks change meaning.
    private func invalidateFragments(scope: NSRange?) {
        guard let manager = textLayoutManager else { return }
        guard let scope, let range = textRange(for: scope) else {
            manager.invalidateLayout(for: manager.documentRange)
            return
        }
        manager.invalidateLayout(for: range)
    }

    /// Converts a character range into a `NSTextRange`.
    private func textRange(for range: NSRange) -> NSTextRange? {
        guard let manager = textLayoutManager,
            let content = manager.textContentManager,
            let start = content.location(
                manager.documentRange.location, offsetBy: range.location),
            let end = content.location(start, offsetBy: range.length)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }

    #if !MARKDEV_QUICKLOOK
    /// Whether this view holds keyboard focus.
    ///
    /// A view with no window counts as focused. Focus is about *another*
    /// responder holding the keyboard, which only means anything once there
    /// is a window to hold it — a detached view driven programmatically
    /// should behave as though the caret it was given is real.
    private var hasKeyboardFocus: Bool {
        guard let window else { return true }
        return window.firstResponder === self
    }

    /// Recomputes the reveal set, restyling only the blocks whose visibility
    /// actually flipped.
    private func updateRevealIfNeeded() {
        // Never from a parse older than the text. AppKit moves the caret in
        // the middle of an edit — the storage already holds the new
        // characters while `parsed` still describes the old ones — and a
        // restyle here would clear text this parse cannot account for and
        // then style it from the wrong blocks. Nothing is lost by waiting:
        // the reparse recomputes the reveal set itself, and folds the blocks
        // whose syntax appeared or disappeared into its own scope.
        //
        // The symptom was a code block that had just swallowed the line after
        // it: the stale pass reset that line to body text, and the scoped
        // pass that followed had no reason to visit it again.
        //
        // The test is `unparsedChange`, not `hasSettledAfterTextChanges`:
        // announced typing clears the pending change in `didChangeText` while
        // the catch-up it scheduled is still on its way, and that catch-up
        // finds nothing to do. Waiting for it as well would drop this reveal
        // change on the floor.
        //
        // A large document's parse is still running once the change has been
        // handed to it, and `parsed` is no newer for that.
        guard unparsedChange == nil, pendingParseRequest == nil else { return }
        // Nothing a caret move can change in source or reading mode: what is
        // revealed there is decided by the mode, not by where the caret is.
        guard RevealPolicy.revealFollowsCaret(mode) else { return }

        let next = RevealPolicy.revealedBlocks(
            in: parsed, selection: selectedRange(), mode: mode)
        guard next != revealedBlocks else { return }

        // Only the blocks entering or leaving the revealed set need work —
        // typically the one being left and the one being entered.
        let changed = next.symmetricDifference(revealedBlocks)
        revealedBlocks = next

        var scope: NSRange?
        for index in changed where parsed.blocks.indices.contains(index) {
            let range = parsed.blocks[index].range
            scope = scope.map { NSUnionRange($0, range) } ?? range
        }
        restyle(scope: scope)
    }

    /// Stops newly typed text inheriting a collapsed marker's 0.01pt font.
    ///
    /// The caret can legitimately sit immediately after hidden syntax — at a
    /// block boundary, for instance. Without this, the next character typed
    /// there would be invisible, which looks exactly like dropped input.
    private func repairTypingAttributes() {
        var attributes = typingAttributes
        if isInPlainTextFallback {
            attributes[.font] = theme.monoFont
            attributes[.foregroundColor] = theme.textColor
            typingAttributes = attributes
            return
        }
        if let font = attributes[.font] as? NSFont,
            font.pointSize <= EditorTheme.hiddenMarkerFontSize
        {
            attributes[.font] = theme.bodyFont
            attributes[.foregroundColor] = theme.textColor
            typingAttributes = attributes
        }
    }

    /// Scrolls to a UTF-16 offset and puts the caret there.
    ///
    /// Selecting rather than only scrolling matters: it reveals the target
    /// block's syntax under the live-preview policy, so arriving at a heading
    /// shows the heading you can edit.
    public func reveal(offset: Int) {
        let length = (markdown as NSString).length
        let clamped = max(0, min(offset, length))
        setSelectedRange(NSRange(location: clamped, length: 0))
        scrollRangeToVisible(NSRange(location: clamped, length: 0))
    }

    /// Toggles the task checkbox at a character offset, if there is one.
    ///
    /// Edits the text rather than any view state: `[ ]` and `[x]` are the
    /// document, so ticking a box is a document change that undo, save, and
    /// the vault index all see like any other edit.
    @discardableResult
    public func toggleTask(at offset: Int) -> Bool {
        guard let storage = textStorage else { return false }
        guard let marker = parsed.spans.first(where: { span in
            span.kind == .taskMarker && NSLocationInRange(offset, span.range)
        }) else { return false }

        let text = storage.string as NSString
        guard marker.range.location + marker.range.length <= text.length else { return false }

        // The state character sits between the brackets: `[ ]` / `[x]`.
        // Any status but a space counts as done, as in Obsidian: `[x]`,
        // `[/]`, `[-]` and friends all untick to `[ ]`.
        let current = text.substring(with: marker.range)
        let status = current.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        let replacement = status.isEmpty ? "[x]" : "[ ]"
        guard current != replacement else { return false }

        // `insertText` rather than editing the storage directly: it is the
        // ordinary input path, so undo, the change notification, and the
        // document binding all behave exactly as they do for typing.
        insertText(replacement, replacementRange: marker.range)
        // The box is drawn, not a real NSButton, so nothing announces the
        // flip on its own — a screen-reader reader ticks it into silence.
        NSAccessibility.post(
            element: self, notification: .announcementRequested,
            userInfo: [
                NSAccessibility.NotificationUserInfoKey.announcement:
                    replacement == "[x]" ? "Checked" : "Unchecked",
                NSAccessibility.NotificationUserInfoKey.priority:
                    NSAccessibilityPriorityLevel.high.rawValue,
            ])
        return true
    }


    /// The task marker whose drawn checkbox covers `point`, if any.
    private func taskMarker(atCheckbox point: CGPoint) -> StyleSpan? {
        let offset = characterIndexForInsertion(at: point)
        guard let marker = parsed.spans.first(where: { span in
            span.kind == .taskMarker
                && NSLocationInRange(min(offset, max(span.range.location, 0)), span.range)
        }) ?? parsed.spans.first(where: { span in
            // The checkbox is drawn in the gutter, left of the text, so a
            // click on it resolves to the first character of the line rather
            // than to the marker itself.
            span.kind == .taskMarker && lineRange(containing: offset).map {
                NSIntersectionRange($0, span.range).length > 0
            } ?? false
        }) else { return nil }
        return marker
    }

    /// The line containing an offset.
    private func lineRange(containing offset: Int) -> NSRange? {
        guard let storage = textStorage else { return nil }
        let text = storage.string as NSString
        guard offset >= 0, offset <= text.length else { return nil }
        return text.lineRange(for: NSRange(location: min(offset, max(text.length - 1, 0)), length: 0))
    }

    // MARK: - Assistive-technology actions

    /// The task marker on the caret's line, if the caret is on a task item.
    private func taskMarkerOnCaretLine() -> StyleSpan? {
        guard let line = lineRange(containing: selectedRange().location) else { return nil }
        return parsed.spans.first { span in
            span.kind == .taskMarker && NSIntersectionRange(line, span.range).length > 0
        }
    }

    /// What can be done to the block under the caret without a mouse.
    ///
    /// ``DocumentAccessibilityIndex`` gives a task's box and a listing's copy
    /// chip elements of their own, which VoiceOver reaches by moving to them.
    /// These custom actions (VO-Command-Space) are for a reader who is already
    /// in the text and should not have to leave it. Both take the code paths
    /// the mouse takes, so undo, save and the vault index see the same edit.
    public override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions = super.accessibilityCustomActions() ?? []
        if let marker = taskMarkerOnCaretLine() {
            let done = (markdown as NSString).substring(with: marker.range)
                .dropFirst().dropLast().trimmingCharacters(in: .whitespaces).isEmpty == false
            let location = marker.range.location
            actions.append(
                NSAccessibilityCustomAction(
                    name: done ? "Mark task as not done" : "Mark task as done"
                ) { [weak self] in
                    MainActor.assumeIsolated { self?.toggleTask(at: location) ?? false }
                })
        }
        if codeBlock(containing: NSRange(location: selectedRange().location, length: 0)) != nil {
            let caret = selectedRange().location
            actions.append(
                NSAccessibilityCustomAction(name: "Copy code block") { [weak self] in
                    MainActor.assumeIsolated { self?.copyCodeBlock(at: caret) ?? false }
                })
        }
        return actions.isEmpty ? nil : actions
    }
    #endif

    // MARK: - Overrides

    /// Follows a wikilink, footnote, in-document heading, or local document link.
    public override func clicked(onLink link: Any, at charIndex: Int) {
        switch LinkClick.classify(link: link) {
        case .wiki(let target) where target.hasPrefix("#"):
            // `[[#Heading]]` and `[[#^block]]` point inside this note; there
            // is no other note to resolve.
            _ = jumpToHeading(anchor: String(target.dropFirst()))
        case .wiki(let target):
            onFollowWikiLink?(target)
        case .footnote(let target):
            jumpToFootnote(target, from: charIndex)
        case .heading(let anchor):
            _ = jumpToHeading(anchor: anchor)
        case .document(let destination):
            // Always return — a nil handler (Peek / Quick Look) must not fall
            // through to NSWorkspace with a scheme-less URL (-50).
            onFollowDocumentLink?(destination)
        case .external:
            super.clicked(onLink: link, at: charIndex)
        case .blocked:
            // Unapproved URL schemes must never be forwarded to AppKit / NSWorkspace.
            return
        }
    }

    /// Scrolls to the definition of a footnote `[^ref]`, or back from definition to reference.
    public func jumpToFootnote(_ ref: String, from origin: Int? = nil) {
        let caret = origin ?? selectedRange().location
        let inDefinition = parsed.blocks.contains {
            $0.kind == .footnoteDefinition
                && NSLocationInRange(caret, $0.range)
                && $0.info == ref
        }
        if origin != nil, inDefinition {
            if let span = parsed.spans.first(where: { span in
                span.kind == .footnoteReference
                    && parsed.target(for: span) == ref
                    && !parsed.blocks.contains { block in
                        block.kind == .footnoteDefinition
                            && NSLocationInRange(span.range.location, block.range)
                    }
            }) {
                setSelectedRange(NSRange(location: span.range.location, length: 0))
                scrollRangeToVisible(span.range)
            }
            return
        }
        if let definition = parsed.blocks.first(where: {
            $0.kind == .footnoteDefinition && $0.info == ref
        }) {
            setSelectedRange(NSRange(location: definition.range.location, length: 0))
            scrollRangeToVisible(definition.range)
            return
        }
        guard let storage = textStorage else { return }
        let text = storage.string as NSString
        let needle = "[^\(ref)]:"
        let range = text.range(of: needle)
        if range.location != NSNotFound {
            setSelectedRange(NSRange(location: range.location, length: 0))
            scrollRangeToVisible(range)
        }
    }

    /// Scrolls to the heading with matching slug or title.
    @discardableResult
    public func jumpToHeading(anchor: String) -> Bool {
        guard let storage = textStorage else { return false }
        if anchor.hasPrefix("^") {
            return jumpToBlock(id: String(anchor.dropFirst()))
        }
        let segments = anchor.split(separator: "#").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if segments.count > 1 {
            return jumpToHeadingPath(segments)
        }
        let text = storage.string as NSString
        let normalisedAnchor = anchor.lowercased().replacingOccurrences(of: "-", with: " ")
        for block in parsed.blocks where block.kind == .heading {
            let range = NSIntersectionRange(block.range, NSRange(location: 0, length: text.length))
            guard range.length > 0 else { continue }
            let line = text.substring(with: range).lowercased()
            let headingText = line.trimmingCharacters(in: CharacterSet(charactersIn: "# \t\r\n"))
            let slug = headingText.replacingOccurrences(of: " ", with: "-")
            if headingText == normalisedAnchor || slug == anchor.lowercased() || headingText.contains(normalisedAnchor) {
                setSelectedRange(NSRange(location: range.location, length: 0))
                scrollRangeToVisible(range)
                return true
            }
        }
        return false
    }

    /// Obsidian's nested heading link, `[[#Setup#macOS]]`: each segment is
    /// looked for inside the section of the heading before it.
    private func jumpToHeadingPath(_ segments: [String]) -> Bool {
        guard let storage = textStorage else { return false }
        let text = storage.string as NSString
        func key(_ value: String) -> String {
            var scalars = String.UnicodeScalarView()
            for scalar in value.lowercased().unicodeScalars
            where CharacterSet.alphanumerics.contains(scalar) {
                scalars.append(scalar)
            }
            return String(scalars)
        }
        let headings: [(level: Int, key: String, range: NSRange)] = parsed.blocks.compactMap {
            block -> (level: Int, key: String, range: NSRange)? in
            guard block.kind == .heading, let level = block.headingLevel else { return nil }
            let range = NSIntersectionRange(block.range, NSRange(location: 0, length: text.length))
            guard range.length > 0 else { return nil }
            let title = text.substring(with: range)
                .trimmingCharacters(in: CharacterSet(charactersIn: "# \t\r\n"))
            return (level, key(title), range)
        }
        var start = 0
        var end = headings.count
        var parentLevel = 0
        var found: NSRange?
        for segment in segments {
            let wanted = key(segment)
            guard
                let index = (start..<end).first(where: {
                    headings[$0].level > parentLevel && headings[$0].key == wanted
                })
            else { return false }
            let level = headings[index].level
            found = headings[index].range
            parentLevel = level
            start = index + 1
            end = (start..<end).first(where: { headings[$0].level <= level }) ?? end
        }
        guard let found else { return false }
        setSelectedRange(NSRange(location: found.location, length: 0))
        scrollRangeToVisible(found)
        return true
    }

    /// Scrolls to the line carrying Obsidian block id `^id`.
    @discardableResult
    public func jumpToBlock(id: String) -> Bool {
        guard let storage = textStorage, !id.isEmpty,
            id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return false }
        let pattern = "(?:^|[ \\t])\\^" + NSRegularExpression.escapedPattern(for: id) + "[ \\t]*$"
        guard
            let expression = try? NSRegularExpression(
                pattern: pattern, options: [.anchorsMatchLines, .caseInsensitive])
        else { return false }
        let text = storage.string as NSString
        guard
            let match = expression.firstMatch(
                in: storage.string, range: NSRange(location: 0, length: text.length))
        else { return false }
        let line = text.lineRange(for: NSRange(location: match.range.location, length: 0))
        setSelectedRange(NSRange(location: line.location, length: 0))
        scrollRangeToVisible(line)
        return true
    }

    /// Whether a callout currently shows folded, after the reader's clicks.
    ///
    /// Compiled in both targets: `calloutLabel` draws the fold glyph in Quick
    /// Look too, where no click can toggle anything and the answer is simply
    /// the fold the note was written with.
    private func isCalloutFolded(_ block: BlockDescriptor) -> Bool {
        let fold = block.calloutFold ?? .fixed
        guard fold != .fixed else { return false }
        return (fold == .collapsed) != toggledCallouts.contains(block.range.location)
    }

    #if MARKDEV_QUICKLOOK
    /// The extension target has one admitted mutation: ``setMarkdown(_:)``
    /// installs the bounded file snapshot. Every AppKit editing route fails
    /// closed, and none of MarkDev's paste/drag implementation is compiled.
    public override func shouldChangeText(
        in affectedCharRange: NSRange,
        replacementString: String?
    ) -> Bool {
        false
    }

    public override func paste(_ sender: Any?) {}

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { [] }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { [] }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { false }
    #else
    /// Ticks a checkbox when one is clicked, before the caret moves.
    public override func mouseDown(with event: NSEvent) {
        if focusManager.isActive {
            clearInteractiveFocus()
        }
        let point = convert(event.locationInWindow, from: nil)
        // Before anything else, and before the caret moves: a chip is drawn on
        // top of the block, so a click that lands on one was meant for it.
        if handleControlClick(at: point) { return }
        // A folded or foldable callout's title strip is its fold control, as
        // in Obsidian — in reading mode too, where there is no caret to
        // unfold it with.
        if toggleCalloutFold(at: point) { return }
        // Only the gutter counts: clicking the item's text should place the
        // caret, not toggle the task.
        if isInCheckboxGutter(point), let marker = taskMarker(atCheckbox: point) {
            toggleTask(at: marker.range.location)
            return
        }
        // After the chips. A zoom chip sits on the same fragment as a link,
        // and the chip is the control that was drawn on top.
        if openHTMLFlowLink(at: point, flags: event.modifierFlags) { return }
        super.mouseDown(with: event)
    }

    /// Opens the HTML href under `point` when this mode treats the click as
    /// navigation. Returns whether it did.
    ///
    /// Reading mode follows a plain click. Live preview keeps the plain click
    /// for the caret — that is what reveals the source — and follows a
    /// command-click. Anything other than http, https, mailto, or tel is
    /// left alone: `javascript:` and `file:` are not this panel's to open.
    @discardableResult
    func openHTMLFlowLink(at point: CGPoint, flags: NSEvent.ModifierFlags) -> Bool {
        guard let href = htmlFlowHref(at: point),
            let url = HTMLFlowLink.openableURL(href),
            htmlFlowClickOpens(flags: flags)
        else { return false }
        NSWorkspace.shared.open(url)
        return true
    }

    private func htmlFlowClickOpens(flags: NSEvent.ModifierFlags) -> Bool {
        switch mode {
        case .reading: return true
        case .livePreview: return flags.contains(.command)
        case .source: return false
        }
    }

    /// The href under `point`, in view coordinates. Nil when the point misses
    /// every registered fragment.
    func htmlFlowHref(at point: CGPoint) -> String? {
        guard htmlFlowFragments.count > 0 else { return nil }
        let origin = textContainerOrigin
        let target = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        var found: [(href: String, location: Int)] = []
        for fragment in htmlFlowFragments.allObjects {
            let frame = fragment.layoutFragmentFrame
            let painted = fragment.renderingSurfaceBounds.offsetBy(dx: frame.minX, dy: frame.minY)
            guard painted.contains(target), isInCurrentLayout(fragment) else { continue }
            let local = CGPoint(x: target.x - frame.minX, y: target.y - frame.minY)
            guard let href = fragment.htmlFlowLink(at: local) else { continue }
            let location = characterRange(of: fragment)?.location ?? 0
            found.append((href, location))
        }
        return found.min { $0.location < $1.location }?.href
    }

    /// Flips the fold of the foldable callout whose collapsed title line is
    /// under `point`. Returns whether it did.
    ///
    /// Only while the title line is collapsed to its label: once the caret
    /// has revealed the callout's source, a click there edits the title.
    @discardableResult
    func toggleCalloutFold(at point: CGPoint) -> Bool {
        guard mode != .source, let storage = textStorage, storage.length > 0 else {
            return false
        }
        let text = storage.string as NSString
        let offset = min(max(characterIndexForInsertion(at: point), 0), text.length - 1)
        guard
            let callout = parsed.blocks.first(where: { block in
                guard block.kind == .callout, (block.calloutFold ?? .fixed) != .fixed,
                    block.range.location >= 0, block.range.location < text.length
                else { return false }
                let title = text.lineRange(
                    for: NSRange(location: block.range.location, length: 0))
                return NSLocationInRange(offset, title)
            }),
            hiddenRanges.hidesWholeLine(at: callout.range.location, in: text)
        else { return false }
        toggleCalloutFold(startingAt: callout.range.location)
        return true
    }

    /// Flips the fold of the callout starting at `location`.
    func toggleCalloutFold(startingAt location: Int) {
        if toggledCallouts.contains(location) {
            toggledCallouts.remove(location)
        } else {
            toggledCallouts.insert(location)
        }
        let scope = parsed.block(startingAt: location, kind: .callout)?.range
        restyle(scope: scope)
    }

    /// Toggles a failed rendered block starting at `location` between its
    /// wrapped failure banner and its native code panel.
    func toggleFailedBlockSource(startingAt location: Int) {
        if toggledFailedBlocks.contains(location) {
            toggledFailedBlocks.remove(location)
        } else {
            toggledFailedBlocks.insert(location)
        }
        let scope =
            renderedBlocks.entries.first(where: { $0.range.location == location })?.range
            ?? parsed.block(startingAt: location)?.range
        restyle(scope: scope)
    }

    /// Whether `point` lands in the gutter the checkbox is drawn into.
    ///
    /// Measured from the clicked line's own indent — the same value the
    /// fragment positions the box from — rather than as a fixed band at the
    /// view's left edge. A fixed band was only ever right for a first-level
    /// item at the margin: indent a task list and the box moves with its text
    /// while the target stays behind, so clicking a checkbox does nothing.
    func isInCheckboxGutter(_ point: CGPoint) -> Bool {
        guard let storage = textStorage, storage.length > 0 else { return false }
        let offset = characterIndexForInsertion(at: point)
        let index = min(max(offset, 0), storage.length - 1)
        let indent =
            (storage.attribute(.paragraphStyle, at: index, effectiveRange: nil)
            as? NSParagraphStyle)?.firstLineHeadIndent ?? 0

        let textStart =
            textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0) + indent
        let gutter = MarkdownLayoutFragment.Metrics.checkboxGutter(scale: theme.scaleFactor)
        return point.x < textStart && point.x >= textStart - gutter
    }

    /// Restyles only the blocks whose reveal state changes on focus transitions.
    /// In `.source` and `.reading` modes reveal does not follow the caret, so
    /// focus transitions require no restyling at all.
    private func restyleForFocusChange() {
        guard RevealPolicy.revealFollowsCaret(mode) else { return }
        let next = RevealPolicy.revealedBlocks(
            in: parsed, selection: selectedRange(), mode: mode)
        let affected = revealedBlocks.union(next)
        revealedBlocks = next

        var scope: NSRange?
        for index in affected where parsed.blocks.indices.contains(index) {
            let range = parsed.blocks[index].range
            scope = scope.map { NSUnionRange($0, range) } ?? range
        }
        if scope == nil, let storage = textStorage, storage.length > 0 {
            let sel = selectedRange()
            if sel.location != NSNotFound {
                let clampedLoc = min(max(sel.location, 0), storage.length - 1)
                let probe = NSRange(
                    location: clampedLoc,
                    length: min(max(sel.length, 1), storage.length - clampedLoc))
                if renderedBlocks.entries.contains(where: {
                    NSIntersectionRange($0.range, probe).length > 0
                }) {
                    scope = probe
                }
            }
        }
        guard let scope else { return }
        restyle(scope: scope)
    }

    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        // Focus changes what is revealed in live preview, so restyle only the
        // affected blocks (skipping modes where reveal does not follow caret).
        if became {
            restyleForFocusChange()
            onFocus?()
        }
        return became
    }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            if focusManager.isActive {
                clearInteractiveFocus()
            }
            restyleForFocusChange()
        }
        return resigned
    }

    public override func keyDown(with event: NSEvent) {
        guard focusManager.isActive else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 53:  // Escape
            clearInteractiveFocus()
        case 36, 76, 49:  // Return, Keypad Enter, Space
            _ = activateFocusedInteractiveElement()
        case 48:  // Tab
            if event.modifierFlags.contains(.shift) {
                _ = focusPreviousInteractiveElement()
            } else {
                _ = focusNextInteractiveElement()
            }
        default:
            clearInteractiveFocus()
            super.keyDown(with: event)
        }
    }

    /// Maps every visible point of a rendered replacement back into the
    /// source block it stands for.
    ///
    /// TextKit knows only about the collapsed opening-fence line; the diagram
    /// height is added by ``MarkdownLayoutFragment``. Its default insertion
    /// lookup therefore starts returning the following paragraph in the lower
    /// half of a compact bitmap. Intercepting the painted replacement is what
    /// makes every part of a diagram—not only a band near its top—a way back
    /// to editable Mermaid source.
    public override func characterIndexForInsertion(at point: NSPoint) -> Int {
        renderedSourceOffset(at: point) ?? super.characterIndexForInsertion(at: point)
    }

    private func renderedSourceOffset(at point: CGPoint) -> Int? {
        guard mode == .livePreview, !renderedBlocks.entries.isEmpty,
            let manager = textLayoutManager
        else { return nil }
        let origin = textContainerOrigin
        let target = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        let documentStart = manager.documentRange.location

        for entry in renderedBlocks.entries where hiddenRanges.covers(entry.range) {
            guard let location = manager.location(
                documentStart, offsetBy: entry.range.location),
                let fragment = manager.textLayoutFragment(for: location)
                    as? MarkdownLayoutFragment,
                fragment.renderedContent != nil,
                let content = fragment.renderedContentRect
            else { continue }
            let frame = fragment.layoutFragmentFrame
            let painted = content.offsetBy(dx: frame.minX, dy: frame.minY)
            guard painted.contains(target) else { continue }

            // Strictly inside the range, so both the reveal policy and the
            // selection nudge recognise this as rendered source. Empty blocks
            // are never rendered, but retain a bounded fallback for malformed
            // external descriptors.
            return min(entry.range.location + 1, NSMaxRange(entry.range))
        }
        return nil
    }

    public override func didChangeText() {
        super.didChangeText()
        guard !isReplacingDocument else { return }
        if !isApplyingAssetTextMutation {
            invalidateAssetIngestion()
        }
        let edit = announcedEdit
        announcedEdit = nil
        if let byteCount = announcedUTF8ByteCount {
            acceptedUTF8ByteCount = byteCount
        } else if let byteCount = MarkdownReadLimits.acceptedDocumentByteCount(markdown) {
            // Undo/redo bypasses `shouldChangeText`; this is its bounded
            // catch-up path.
            acceptedUTF8ByteCount = byteCount
        }
        announcedUTF8ByteCount = nil
        reparse(edit: edit)
        // After the reparse, and not on the replacement path: `setMarkdown`
        // has already cleared the issues and told observers, so reporting
        // again here would announce a set nothing has moved.
        if issuesDidMove {
            issuesDidMove = false
            onIssues?(storedIssues)
        }
    }

    /// Notices every character change the storage makes, and reparses the ones
    /// nothing else did.
    ///
    /// Undo and redo are why this exists. AppKit replays them straight into
    /// `NSTextStorage`: verified in a real window, with a real first responder
    /// and AppKit's own undo manager, neither `shouldChangeText` nor
    /// `didChangeText` fires. Before this, ⌘Z left the document styled for
    /// text it no longer contained — permanently, until something else
    /// happened to restyle it.
    ///
    /// The work is deferred rather than done here. This notification arrives
    /// *inside* the storage's edit cycle, where an observer may adjust
    /// attributes but must not open an editing cycle of its own — and a
    /// restyle does exactly that. One turn of the runloop later the cycle has
    /// finished and the same scoped restyle typing gets can be applied safely.
    /// An announced edit never reaches the catch-up: `didChangeText` runs
    /// first and clears the change.
    ///
    /// Attribute-only edits — every restyle this class performs — carry no
    /// `.editedCharacters`, so styling cannot feed itself back in here.
    @objc private func storageDidProcessEditing(_ note: Notification) {
        guard let storage = note.object as? NSTextStorage, storage === textStorage,
            storage.editedMask.contains(.editedCharacters),
            !isStyling, !isReplacingDocument
        else { return }

        let edited = storage.editedRange
        let delta = storage.changeInLength
        let wasAnnounced = awaitingAnnouncedStorageChange
        awaitingAnnouncedStorageChange = false
        if !wasAnnounced, !isApplyingAssetTextMutation {
            let (replacedLength, overflow) = edited.length.subtractingReportingOverflow(delta)
            if !overflow, replacedLength >= 0 {
                adjustPendingAssetInsertion(
                    for: NSRange(location: edited.location, length: replacedLength),
                    replacementLength: edited.length)
            } else {
                pendingAssetInsertion = nil
            }
            invalidateAssetIngestion()
        }
        if let byteCount = announcedUTF8ByteCount {
            acceptedUTF8ByteCount = byteCount
        } else if let byteCount = MarkdownReadLimits.acceptedDocumentByteCount(storage.string) {
            // Undo/redo and direct storage edits have no preflight record, so
            // their uncommon catch-up path measures the authoritative buffer.
            acceptedUTF8ByteCount = byteCount
        }
        let (editedEnd, endOverflow) = edited.location.addingReportingOverflow(edited.length)
        let (replacedLength, lengthOverflow) = edited.length.subtractingReportingOverflow(delta)
        if edited.location >= 0, edited.length >= 0, !endOverflow,
            editedEnd <= storage.length, !lengthOverflow, replacedLength >= 0
        {
            unparsedChange = .scoped(
                TextEdit(
                    range: edited,
                    delta: delta,
                    replacement: (storage.string as NSString).substring(with: edited)))
        } else {
            unparsedChange = .whole
        }

        guard !isCatchUpScheduled else { return }
        isCatchUpScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isCatchUpScheduled = false
            guard let pending = self.unparsedChange else { return }
            self.unparsedChange = nil
            switch pending {
            case .scoped(let edit): self.reparse(edit: edit)
            case .whole: self.reparse()
            }
            // What `didChangeText` would have posted. Without it the delegate
            // never learns of an undo: the document model keeps the text that
            // was undone, Save writes it, and the next view update pushes it
            // back over the reader's undo.
            NotificationCenter.default.post(
                name: NSText.didChangeNotification, object: self)
        }
    }

    /// Captures every edit the text view is about to make.
    ///
    /// Typing, pasting and deleting all pass through here, which is what lets
    /// them be reparsed synchronously — before the next frame draws. Undo does
    /// not, and is picked up by ``storageDidProcessEditing(_:)`` instead.
    public override func shouldChangeText(
        in affectedCharRange: NSRange,
        replacementString: String?
    ) -> Bool {
        guard let storage = textStorage,
            affectedCharRange.location >= 0,
            affectedCharRange.length >= 0
        else { return false }
        let (rangeEnd, rangeOverflow) = affectedCharRange.location.addingReportingOverflow(
            affectedCharRange.length)
        guard !rangeOverflow, rangeEnd <= storage.length else { return false }

        let replacement = replacementString ?? ""
        let removed = (storage.string as NSString)
            .substring(with: affectedCharRange).utf8.count
        let (withoutRemoved, subtractOverflow) = acceptedUTF8ByteCount
            .subtractingReportingOverflow(removed)
        let (proposedByteCount, addOverflow) = withoutRemoved.addingReportingOverflow(
            replacement.utf8.count)
        guard !subtractOverflow, withoutRemoved >= 0, !addOverflow,
            proposedByteCount <= MarkdownReadLimits.maximumDocumentBytes
        else {
            announcedEdit = nil
            announcedUTF8ByteCount = nil
            return false
        }

        if let replacementString, !isStyling {
            let inserted = (replacementString as NSString).length
            let (delta, deltaOverflow) = inserted.subtractingReportingOverflow(
                affectedCharRange.length)
            guard !deltaOverflow else { return false }
            announcedEdit = TextEdit(
                range: NSRange(location: affectedCharRange.location, length: inserted),
                delta: delta,
                replacement: replacementString)

            // Carried through the edit rather than thrown away, so fixing one
            // mistake does not erase every other underline in the document.
            // This is the same hook the incremental parser uses precisely
            // because it is the one place that sees both halves of the edit.
            if !storedIssues.isEmpty {
                let moved = storedIssues.applying(
                    edit: affectedCharRange, replacementLength: inserted)
                if moved != storedIssues {
                    storedIssues = moved
                    issuesDidMove = true
                }
            }
        }

        let allowed = super.shouldChangeText(
            in: affectedCharRange, replacementString: replacementString)
        if allowed {
            announcedUTF8ByteCount = proposedByteCount
            awaitingAnnouncedStorageChange = true
            if !isApplyingAssetTextMutation {
                adjustPendingAssetInsertion(
                    for: affectedCharRange,
                    replacementLength: (replacement as NSString).length)
            }
        } else {
            // A refused edit never reaches `didChangeText`, so its record would
            // sit here and be consumed by whatever edit came next — describing
            // a change to the document that never happened, at offsets that
            // mean something else now.
            announcedEdit = nil
            awaitingAnnouncedStorageChange = false
            announcedUTF8ByteCount = nil
        }
        return allowed
    }

    /// Whether every change to the text has been parsed and drawn.
    ///
    /// `false` between an unannounced edit — undo, redo, or anything written
    /// straight into the storage — and the catch-up that reparses it a runloop
    /// turn later. Tests that inspect styling need to wait for this; the app
    /// never has to, because the turn happens before the next frame.
    var hasSettledAfterTextChanges: Bool {
        unparsedChange == nil && !isCatchUpScheduled && fallbackRecovery == nil
            && activeParseTask == nil
    }

    /// Whether the catch-up for an undo or redo is still due: until it runs, a
    /// runloop turn later, the delegate has not been told of the change.
    var hasUnreportedChange: Bool { unparsedChange != nil }

    /// Whether ``storedIssues`` changed during the in-flight edit and the
    /// observers still have to be told.
    private var issuesDidMove = false

    // MARK: - Writing tools

    /// Whether an assistant edit can be applied at all.
    ///
    /// Reading mode is genuinely read-only, so a Replace button there would be
    /// a button that does nothing.
    public var acceptsAssistedEdits: Bool { isEditable }

    /// Replaces `range` with `replacement` as one undoable action.
    ///
    /// Routed through `shouldChangeText` / `didChangeText` rather than writing
    /// to the storage directly. That triad is what registers undo, and it is
    /// also what feeds this view's own override the range and the replacement
    /// the incremental parser needs — a raw `replaceCharacters` would leave
    /// both the undo stack and the parse silently out of step with the text.
    @discardableResult
    public func applyAssistedEdit(
        range: NSRange,
        replacement: String,
        actionName: String
    ) -> Bool {
        guard isEditable, let storage = textStorage else { return false }
        guard range.location >= 0, range.length >= 0 else { return false }
        let (rangeEnd, overflow) = range.location.addingReportingOverflow(range.length)
        guard !overflow, rangeEnd <= storage.length else { return false }
        guard shouldChangeText(in: range, replacementString: replacement) else { return false }

        undoManager?.setActionName(actionName)
        storage.replaceCharacters(in: range, with: replacement)
        didChangeText()

        let inserted = NSRange(
            location: range.location, length: (replacement as NSString).length)
        setSelectedRange(inserted)
        scrollRangeToVisible(inserted)
        return true
    }

    /// Where to point a popover for `range`, in this view's coordinates.
    ///
    /// `firstRect(forCharacterRange:)` answers in *screen* coordinates — it
    /// exists for the input method's candidate window — so the result has to
    /// come back through the window to be usable as a positioning rect.
    public func anchorRect(for range: NSRange) -> NSRect {
        scrollRangeToVisible(range)
        var actual = NSRange()
        let onScreen = firstRect(forCharacterRange: range, actualRange: &actual)
        guard !onScreen.isEmpty, let window else {
            // No window yet, or a range the layout cannot place: the middle of
            // what is visible is a defensible place for a panel to appear.
            return NSRect(x: visibleRect.midX, y: visibleRect.midY, width: 1, height: 1)
        }
        return convert(window.convertFromScreen(onScreen), from: nil)
    }

    /// Diagnostics for the incremental parser: how many edits avoided a
    /// reparse, how many needed one, and how often the two text copies had to
    /// be resynchronised.
    public var parseStatistics: (shifted: Int, full: Int, resyncs: Int) {
        let stats = document.snapshot
        return (stats.shiftedEdits, stats.fullReparses, stats.resyncs)
    }
    #endif

    /// Moves the caret over collapsed syntax as though it were not there.
    ///
    /// This is the one place the editor must disagree with TextKit: the
    /// characters exist in storage, so left/right arrow would otherwise stop
    /// inside an invisible `**` and appear to hang. Ranged selections are
    /// left alone — a selection that spans hidden syntax *should* include it,
    /// so copying yields real Markdown.
    public override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting: Bool
    ) {
        let adjusted: [NSValue]
        if !hiddenRanges.ranges.isEmpty, !stillSelecting, ranges.count == 1,
            let range = ranges.first?.rangeValue, range.length == 0,
            !landsInRenderedSource(range.location)
        {
            let previous = selectedRange()
            let forward = range.location >= previous.location
            let moved = hiddenRanges.nudge(range.location, forward: forward)
            adjusted = [NSValue(range: NSRange(location: moved, length: 0))]
        } else {
            adjusted = ranges
        }

        super.setSelectedRanges(adjusted, affinity: affinity, stillSelecting: stillSelecting)

        if let storage = textStorage {
            let sel = adjusted.first?.rangeValue ?? NSRange(location: 0, length: 0)
            let clamped = NSIntersectionRange(sel, NSRange(location: 0, length: storage.length))
            if sel.length > 0, clamped.length > 0 {
                let selectedString = (storage.string as NSString).substring(with: clamped)
                let words = selectedString.split(whereSeparator: { $0.isWhitespace }).count
                let chars = selectedString.count
                onSelectionStatsChanged?(words, chars)
            } else {
                onSelectionStatsChanged?(0, 0)
            }
        }

        // Safe to style from `parsed` here: a text change reparses inside the
        // storage's own edit cycle, which finishes before AppKit moves the
        // caret. Styling from a parse older than the text is what wrote the
        // previous document's ranges onto the new one.
        #if !MARKDEV_QUICKLOOK
        if !stillSelecting, !isStyling {
            updateRevealIfNeeded()
        }
        #endif
    }

    /// Whether `offset` is inside the collapsed source of a block drawn as
    /// content — a diagram, a formula, a picture.
    ///
    /// Such a run is not nudged over, and that is the difference between a
    /// diagram you can edit and one you cannot. The nudge is measured against
    /// the ranges hidden for the *previous* caret, and its rule — "a collapsed
    /// marker behaves as though it were zero-width" — is right for a two-character
    /// `**`, whose block is revealed either way. A rendered block's collapsed
    /// run is its *whole source*: nudging out of it sends every click on the
    /// diagram to the character before the opening fence, so the caret never
    /// arrives inside, the block never reveals, and the first thing typed lands
    /// in front of the ```` ``` ```` instead of in the graph.
    ///
    /// Only in live preview, which is the one mode where arriving reveals
    /// anything: source mode collapses nothing to begin with, and reading mode
    /// has no caret to place.
    private func landsInRenderedSource(_ offset: Int) -> Bool {
        guard mode == .livePreview, let entry = renderedBlocks.entry(
            overlapping: NSRange(location: offset, length: 0))
        else { return false }
        return hiddenRanges.covers(entry.range)
    }
}

extension MarkdownTextView: @preconcurrency NSTextLayoutManagerDelegate {
    /// Hands back a fragment that knows how to draw its block's decoration.
    ///
    /// Called during layout for every paragraph, so the decoration lookup has
    /// to be cheap — it scans the block list, which is small and already in
    /// memory.
    /// Captures the theme's drawing colours against *this view's* appearance.
    ///
    /// `NSColor.cgColor` resolves a dynamic colour there and then, against
    /// `NSAppearance.current` — which outside a draw call is whatever AppKit
    /// last set, not the view's. Read carelessly, a panel meant to be 4% black
    /// in light mode is captured as 7% *white*, and paints invisibly onto a
    /// white page. Only the vivid colours survive that, which is why a callout
    /// would still show while a code panel silently would not.
    func makePalette() -> BlockDecorationPalette {
        var palette: BlockDecorationPalette?
        effectiveAppearance.performAsCurrentDrawingAppearance {
            palette = BlockDecorationPalette(theme: theme)
        }
        return palette ?? BlockDecorationPalette(theme: theme)
    }

    /// Recaptures the palette when the system flips between light and dark.
    ///
    /// The palette lives in one shared store, so replacing it reaches every
    /// fragment at once — including the ones TextKit keeps cached off screen,
    /// which no walk can reliably enumerate. Rendered bitmaps are a different
    /// story: they are per-fragment state, so they are re-resolved here for
    /// what is on screen, and by the fragments themselves (a generation
    /// stamp compared at draw time) for everything else.
    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // Diagrams are rasterised per appearance, so the warmed set belongs to
        // the palette that has just been replaced.
        prefetchRenderedContent()
        // Table cells are styled into attributed strings, which bake their
        // colours in — unlike the palette, they cannot be swapped on a
        // fragment already laid out, so they are rebuilt from scratch.
        tableLayout.flush()
        reresolveTableFragments()
        paletteStore.replace(makePalette())
        reresolveRenderedContentInView()
        resolvedInlineMathRanges.removeAll()
        refreshInlineMathTypesetting()
        needsDisplay = true
    }

    /// Re-resolves rendered content on every fragment in the current layout.
    ///
    /// The eager half of appearance handling: fragments on screen redraw
    /// immediately. Fragments TextKit has cached but is not drawing are caught
    /// by the generation stamp each carries — see
    /// ``MarkdownLayoutFragment/refreshRenderedContentIfStale()``.
    func reresolveRenderedContentInView() {
        guard let manager = textLayoutManager else { return }
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location) { fragment in
            guard let fragment = fragment as? MarkdownLayoutFragment else { return true }
            fragment.refreshRenderedContentIfStale(using: self)
            return true
        }
    }

    /// Re-solves tables once the geometry has settled.
    ///
    /// Three hooks for one question, because none of them alone is late
    /// enough. `setFrameSize` fires while the text container is still
    /// reporting the previous width; `layout()` fires before TextKit has laid
    /// the text out into the new container; only by the time the view is about
    /// to draw are the frame, the container and the fragments all settled.
    /// Each is guarded by the width last solved for, so whichever runs second
    /// and third does nothing.
    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resolveTablesIfWidthChanged()
        resolveInlineMathIfWidthChanged()
        if !inLiveResize {
            prefetchRenderedContent()
        }
        scheduleAccessibilityLayoutNotification()
    }

    public override func layout() {
        super.layout()
        resolveTablesIfWidthChanged()
        resolveInlineMathIfWidthChanged()
        if !inLiveResize {
            prefetchRenderedContent()
        }
    }

    public override func viewWillDraw() {
        super.viewWillDraw()
        resolveTablesIfWidthChanged()
        resolveInlineMathIfWidthChanged()
        // The same three hooks the tables use, for the same reason: the frame
        // is set before the container has tracked it, and the container tracks
        // before TextKit has laid text into it. A warm made against a width
        // that is about to change is a cache full of misses.
        if !inLiveResize {
            prefetchRenderedContent()
        }
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        resolveTablesIfWidthChanged()
        resolveInlineMathIfWidthChanged()
        _ = resolveVisibleFragmentsForCurrentWidth(onlyStale: true)
        resolveVisibleInlineMathForCurrentWidth()
        prefetchRenderedContent()
    }

    public func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        let fragment = MarkdownLayoutFragment(
            textElement: textElement, range: textElement.elementRange)
        fragment.paletteStore = paletteStore
        fragment.textView = self

        guard let documentStart = textLayoutManager.documentRange.location as NSTextLocation?,
            let elementRange = textElement.elementRange
        else { return fragment }

        let start = textLayoutManager.offset(from: documentStart, to: elementRange.location)
        let end = textLayoutManager.offset(from: documentStart, to: elementRange.endLocation)
        guard start >= 0, end >= start else { return fragment }

        let range = NSRange(location: start, length: end - start)
        fragment.sourceCharacterRange = range
        fragment.decoration = BlockDecoration.decoration(
            for: range, in: parsed, rendered: renderedBlocks, hidden: hiddenRanges)
        resolveRenderedContent(for: fragment)
        resolveTableRow(for: fragment, at: range)
        resolveFrontmatter(for: fragment, at: range)
        resolveCollapsedSyntax(for: fragment, at: range)
        // Last: a zoom chip is offered only where there is a picture to open,
        // which is not known until the content above has been resolved.
        resolveControls(for: fragment, at: range)
        fragment.stampedGeneration = paletteStore.generation
        fragment.stampedWidthGeneration = widthGeneration
        return fragment
    }
}

extension MarkdownTextView {
    /// Solves the grid this fragment's table row is drawn against.
    ///
    /// Only while the row's source is collapsed. With the caret in the table
    /// the Markdown is on screen to be edited, and a grid drawn over it would
    /// be the same row stated twice.
    func resolveTableRow(for fragment: MarkdownLayoutFragment, at range: NSRange) {
        // Cleared first: this runs again on a fragment that already has a
        // grid — after a resize, or a change of appearance — and a row that
        // has since been revealed must lose the grid rather than keep the one
        // it had.
        fragment.tableRow = nil

        guard case .tableRow = fragment.decoration,
            let text = textStorage?.string as NSString?,
            hiddenRanges.covers(range),
            let table = table(containing: range)
        else { return }

        fragment.tableRow = tableLayout.layout(
            forRowAt: range, inTable: table, document: parsed, text: text,
            availableWidth: tableWidth, theme: theme, ink: resolvedInk,
            directory: documentDirectory, appearance: effectiveAppearance)
    }

    /// Lays out the key/value panel for collapsed frontmatter.
    func resolveFrontmatter(for fragment: MarkdownLayoutFragment, at range: NSRange) {
        fragment.frontmatter = nil
        guard case .frontmatter = fragment.decoration,
            let text = textStorage?.string as NSString?,
            let block = parsed.blocks.first(where: {
                $0.kind == .frontmatter && NSIntersectionRange($0.range, range).length > 0
            })
        else { return }
        let raw = CodeBlockSource.copyText(of: block, in: parsed, text: text)
        let format: FrontmatterFormat = block.data == 1 ? .toml : .yaml
        let entries = FrontmatterLayout.parse(raw, format: format)
        var resolvedKeyColor = theme.secondaryColor.cgColor
        var resolvedValueColor = resolvedInk.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedKeyColor = theme.secondaryColor.cgColor
            resolvedValueColor = resolvedInk.cgColor
        }
        fragment.frontmatter = FrontmatterLayout.make(
            entries: entries,
            availableWidth: tableWidth,
            theme: theme,
            keyColor: resolvedKeyColor,
            valueColor: resolvedValueColor)
    }

    /// Returns the active scroll viewport in this view's coordinates, or `nil`
    /// when detached from a scroll view (e.g. headless unit tests).
    private func effectiveViewportRect() -> CGRect? {
        if !visibleRect.isEmpty { return visibleRect }
        if let clip = enclosingScrollView?.contentView, !clip.bounds.isEmpty {
            return convert(clip.bounds, from: clip)
        }
        return nil
    }

    /// Visits the fragments whose frames intersect `viewport`, which is in this
    /// view's coordinates.
    ///
    /// Enumeration starts from a text location, not a point. The point lookup
    /// is the cheap way to find one, but it answers from TextKit's usage bounds,
    /// which lag after an edit (see ``blockControl(at:)``) and return nil below
    /// that edge. TextKit's own viewport is next, when it does not start past
    /// `viewport`; the document start is always correct, only slower.
    private func enumerateFragments(
        in viewport: CGRect,
        of manager: NSTextLayoutManager,
        _ visit: (NSTextLayoutFragment) -> Void
    ) {
        let origin = textContainerOrigin
        let target = viewport.offsetBy(dx: -origin.x, dy: -origin.y)
        let hit = manager.textLayoutFragment(for: CGPoint(x: 0, y: max(0, target.minY)))
            ?? manager.textViewportLayoutController.viewportRange
            .flatMap { manager.textLayoutFragment(for: $0.location) }
        let start: any NSTextLocation
        if let hit, hit.layoutFragmentFrame.minY <= max(0, target.minY) {
            start = hit.rangeInElement.location
        } else {
            start = manager.documentRange.location
        }
        // Laid out as it goes: a fragment TextKit has not reached reports an
        // empty frame at the origin, so without this every unvisited line of
        // the document counts as on screen and the walk never stops.
        manager.enumerateTextLayoutFragments(from: start, options: .ensuresLayout) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.minY > target.maxY { return false }
            if frame.maxY >= target.minY { visit(fragment) }
            return true
        }
    }

    /// Character range intersecting the current viewport, derived from laid-out
    /// fragments inside ``effectiveViewportRect()`` (falling back to TextKit 2's
    /// viewport range).
    private func visibleCharacterRange() -> NSRange? {
        guard let manager = textLayoutManager else { return nil }
        let start = manager.documentRange.location
        if let viewport = effectiveViewportRect() {
            var range: NSRange?
            enumerateFragments(in: viewport, of: manager) { fragment in
                guard let element = fragment.textElement?.elementRange else { return }
                let from = manager.offset(from: start, to: element.location)
                let to = manager.offset(from: start, to: element.endLocation)
                guard from >= 0, to >= from else { return }
                let fragRange = NSRange(location: from, length: to - from)
                range = range.map { NSUnionRange($0, fragRange) } ?? fragRange
            }
            if let range { return range }
        }
        if let viewportRange = manager.textViewportLayoutController.viewportRange {
            let from = manager.offset(from: start, to: viewportRange.location)
            let to = manager.offset(from: start, to: viewportRange.endLocation)
            if from >= 0, to >= from {
                return NSRange(location: from, length: to - from)
            }
        }
        return nil
    }

    /// Re-resolves a single fragment's width-dependent layout (table row,
    /// frontmatter, HTML flow, or column-filling image) and stamps it with the
    /// current ``widthGeneration``.
    @discardableResult
    func refreshFragmentForCurrentWidth(_ fragment: MarkdownLayoutFragment) -> Bool {
        defer { fragment.stampedWidthGeneration = widthGeneration }
        let isTable: Bool
        if case .tableRow = fragment.decoration { isTable = true } else { isTable = false }
        let isFrontmatter: Bool
        if case .frontmatter = fragment.decoration { isFrontmatter = true } else {
            isFrontmatter = false
        }
        let isWidthDependentRendered: Bool
        switch fragment.decoration.rendered?.kind {
        case .htmlFlow:
            isWidthDependentRendered = true
        case .image where fragment.decoration.rendered?.fillsColumn == true:
            isWidthDependentRendered = true
        default:
            isWidthDependentRendered = false
        }
        guard isTable || isFrontmatter || isWidthDependentRendered else { return false }

        if (isTable || isFrontmatter),
            let manager = textLayoutManager,
            let element = fragment.textElement?.elementRange
        {
            let start = manager.documentRange.location
            let from = manager.offset(from: start, to: element.location)
            let to = manager.offset(from: start, to: element.endLocation)
            if from >= 0, to >= from {
                let range = NSRange(location: from, length: to - from)
                if isTable { resolveTableRow(for: fragment, at: range) }
                if isFrontmatter { resolveFrontmatter(for: fragment, at: range) }
            }
        }
        if isWidthDependentRendered {
            resolveRenderedContent(for: fragment)
        }
        return true
    }

    /// Re-resolves width-dependent fragments intersecting the active viewport
    /// (or all laid-out fragments when detached from a scroll view),
    /// invalidating only the updated fragment ranges and never
    /// `manager.documentRange`.
    @discardableResult
    func resolveVisibleFragmentsForCurrentWidth(
        onlyStale: Bool = true,
        sawAnyFragment: UnsafeMutablePointer<Bool>? = nil
    ) -> Int {
        guard let manager = textLayoutManager else { return 0 }
        let hasFrontmatter = parsed.blocks.contains { $0.kind == .frontmatter }
        let hasHTMLFlow = renderedBlocks.entries.contains {
            if case .htmlFlow = $0.content.kind { return true }
            return $0.content.fillsColumn
        }
        guard !tableBlocks.isEmpty || hasFrontmatter || hasHTMLFlow else {
            lastResizeResolvedFragmentCount = 0
            lastResizeInvalidatedDocumentRange = false
            return 0
        }

        var resolved = 0
        var enumerated = false
        var rangesToInvalidate: [NSTextRange] = []

        func visit(_ fragment: NSTextLayoutFragment) {
            enumerated = true
            guard let fragment = fragment as? MarkdownLayoutFragment else { return }
            if onlyStale, fragment.stampedWidthGeneration == widthGeneration { return }
            if refreshFragmentForCurrentWidth(fragment) {
                resolved += 1
                rangesToInvalidate.append(fragment.rangeInElement)
            }
        }

        if let viewport = effectiveViewportRect() {
            enumerateFragments(in: viewport, of: manager, visit)
        } else {
            manager.enumerateTextLayoutFragments(from: manager.documentRange.location) { fragment in
                visit(fragment)
                return true
            }
        }

        sawAnyFragment?.pointee = enumerated
        for range in rangesToInvalidate {
            manager.invalidateLayout(for: range)
        }
        lastResizeResolvedFragmentCount = resolved
        lastResizeInvalidatedDocumentRange = rangesToInvalidate.contains {
            $0.isEqual(to: manager.documentRange)
        }
        return resolved
    }

    /// Re-solves the grid of every laid-out table row and frontmatter fragment,
    /// invalidating only the resolved fragment ranges.
    @discardableResult
    func reresolveTableFragments() -> Int {
        guard let manager = textLayoutManager else { return 0 }
        let hasFrontmatter = parsed.blocks.contains { $0.kind == .frontmatter }
        guard !tableBlocks.isEmpty || hasFrontmatter else {
            return 0
        }
        let start = manager.documentRange.location
        var resolved = 0
        var rangesToInvalidate: [NSTextRange] = []

        manager.enumerateTextLayoutFragments(from: start) { fragment in
            guard let fragment = fragment as? MarkdownLayoutFragment,
                let element = fragment.textElement?.elementRange
            else { return true }
            let isTable: Bool
            if case .tableRow = fragment.decoration { isTable = true } else { isTable = false }
            let isFrontmatter: Bool
            if case .frontmatter = fragment.decoration { isFrontmatter = true } else {
                isFrontmatter = false
            }
            guard isTable || isFrontmatter else { return true }
            let from = manager.offset(from: start, to: element.location)
            let to = manager.offset(from: start, to: element.endLocation)
            guard from >= 0, to >= from else { return true }
            resolveTableRow(for: fragment, at: NSRange(location: from, length: to - from))
            resolveFrontmatter(for: fragment, at: NSRange(location: from, length: to - from))
            fragment.stampedWidthGeneration = widthGeneration
            rangesToInvalidate.append(fragment.rangeInElement)
            resolved += 1
            return true
        }

        for range in rangesToInvalidate {
            manager.invalidateLayout(for: range)
        }
        return resolved
    }

    /// Re-solves width-dependent fragments when the column width changes,
    /// bumping ``widthGeneration`` so off-screen fragments update lazily on
    /// scroll while visible fragments update immediately.
    func resolveTablesIfWidthChanged() {
        let hasFrontmatter = parsed.blocks.contains { $0.kind == .frontmatter }
        let hasHTMLFlow = renderedBlocks.entries.contains {
            if case .htmlFlow = $0.content.kind { return true }
            return $0.content.fillsColumn
        }
        guard !tableBlocks.isEmpty || hasFrontmatter || hasHTMLFlow else {
            lastTableWidth = tableWidth
            return
        }
        let width = tableWidth
        // A half-point tolerance, matching the viewport clamp: backing-store
        // rounding routinely moves the width by less than that, and re-solving
        // every table on every frame of a live resize would be a cost paid for
        // nothing.
        guard abs(width - lastTableWidth) > 0.5 else { return }
        widthGeneration &+= 1
        if widthGeneration == 0 { widthGeneration = 1 }
        var sawAnyFragment = false
        let resolved = resolveVisibleFragmentsForCurrentWidth(
            onlyStale: true, sawAnyFragment: &sawAnyFragment)
        guard resolved > 0 || sawAnyFragment else { return }
        lastTableWidth = width
    }

    /// Re-lays out README HTML fragments after a resize, invalidating only the
    /// resolved fragment ranges.
    @discardableResult
    func reresolveHTMLFlowFragments() -> Int {
        guard let manager = textLayoutManager else { return 0 }
        let start = manager.documentRange.location
        var resolved = 0
        var rangesToInvalidate: [NSTextRange] = []
        manager.enumerateTextLayoutFragments(from: start) { fragment in
            guard let fragment = fragment as? MarkdownLayoutFragment else { return true }
            switch fragment.decoration.rendered?.kind {
            case .htmlFlow:
                break
            case .image where fragment.decoration.rendered?.fillsColumn == true:
                break
            default:
                return true
            }
            resolveRenderedContent(for: fragment)
            fragment.stampedWidthGeneration = widthGeneration
            rangesToInvalidate.append(fragment.rangeInElement)
            resolved += 1
            return true
        }
        for range in rangesToInvalidate {
            manager.invalidateLayout(for: range)
        }
        return resolved
    }

    /// The width a table has to lay itself out in.
    ///
    /// Read from the text container rather than from `bounds`: the container
    /// is what the text is actually wrapped to, and it is correct during the
    /// first layout pass, when `bounds` can still be zero. The floor matters
    /// more than it looks — a row's source is collapsed whether or not a grid
    /// was solved for it, so a width of zero would not render a narrow table,
    /// it would render *no* table, and the check that failed would be
    /// indistinguishable from a table with nothing in it.
    var tableWidth: CGFloat {
        let inset = MarkdownLayoutFragment.Metrics.panelInset * 2
        if let container = textLayoutManager?.textContainer {
            let width = container.size.width - container.lineFragmentPadding * 2 - inset
            if width.isFinite, width > 1 { return width }
        }
        return max(bounds.width - theme.insets.width * 2 - inset, Metrics.narrowestTable)
    }

    /// The table containing `range`.
    ///
    /// Delegates to ``ParsedDocument/table(containing:)``, the one owner of
    /// that question; this wrapper keeps the per-parse index story out of
    /// call sites.
    private func table(containing range: NSRange) -> BlockDescriptor? {
        parsed.table(containing: range)
    }

    enum Metrics {
        /// The least width a table is ever solved for.
        static let narrowestTable: CGFloat = 120
    }
}

// MARK: - Block controls

extension MarkdownTextView {
    /// Decides which chips this fragment offers.
    ///
    /// Resolved here rather than in ``BlockDecoration`` for the reason
    /// ``resolveCollapsedSyntax(for:at:)`` is: it is not a question about the
    /// parse. A zoom chip needs a window to open, which a Quick Look extension
    /// does not have, and it needs a picture that actually rendered — a block
    /// showing its failure has nothing to enlarge.
    func resolveControls(for fragment: MarkdownLayoutFragment, at range: NSRange) {
        #if MARKDEV_QUICKLOOK
        // Controls are app authority, not renderer output. Keep the canonical
        // fragment type but compile no copy/zoom/toggle offer or action into
        // Quick Look.
        fragment.offersCopy = false
        fragment.offersZoom = false
        fragment.offersSourceToggle = false
        fragment.sourceToggleShowingSource = false
        fragment.copyConfirmed = false
        fragment.hoveredControl = nil
        #else
        fragment.offersCopy = false
        fragment.offersZoom = false
        fragment.offersSourceToggle = false
        fragment.sourceToggleShowingSource = false
        switch fragment.decoration {
        case .code(let edge, _):
            // The head of the block only: the chip belongs to the panel, and
            // one per line of a fence would be a column of them.
            fragment.offersCopy = edge.roundsTop && hasCopyableCode(at: range)
            if mode != .source, edge.roundsTop,
                let entry = renderedBlocks.entry(overlapping: range),
                toggledFailedBlocks.contains(entry.range.location)
            {
                fragment.offersSourceToggle = true
                fragment.sourceToggleShowingSource = true
            }
        case .rendered:
            fragment.offersZoom =
                ContentZoomViewer.isAvailable && fragment.renderedContentRect != nil
            if fragment.renderFailure != nil,
                Self.supportsSourceToggle(fragment.decoration.rendered)
            {
                fragment.offersSourceToggle = true
                fragment.sourceToggleShowingSource = false
            }
            if !fragment.renderPending {
                noteSourceOffer(fragment.offersSourceToggle, at: range)
            }
        default:
            break
        }
        // Re-derived rather than carried on the fragment, because a fragment is
        // rebuilt whenever its block is restyled — and a confirmation that
        // disappeared because the reader typed somewhere else would read as the
        // copy having been undone.
        fragment.copyConfirmed = fragment.offersCopy && confirmedCopyLine == range

        // Registered here because this is the one place that decides a fragment
        // offers a control, so the set hit-testing searches cannot fall out of
        // step with the set that draws.
        if fragment.offersCopy || fragment.offersZoom || fragment.offersSourceToggle {
            controlFragments.add(fragment)
        } else {
            controlFragments.remove(fragment)
        }
        #endif
    }

    #if !MARKDEV_QUICKLOOK
    /// Whether a failed rendered block has a native `.code` panel to toggle to.
    private static func supportsSourceToggle(_ block: RenderedBlock?) -> Bool {
        switch block?.kind {
        case .diagram, .math: true
        default: false
        }
    }
    /// Whether the block at `range` has any code to put on the pasteboard.
    ///
    /// An empty fence offers no chip: a control that can only ever do nothing
    /// is worse than no control.
    private func hasCopyableCode(at range: NSRange) -> Bool {
        guard let text = textStorage?.string as NSString?,
            let block = codeBlock(containing: range)
        else { return false }
        return CodeBlockSource.hasCode(of: block, in: parsed, text: text)
    }

    /// The code-like block covering `range`, found by binary search.
    ///
    /// The same search ``table(containing:)`` makes, over an index built once
    /// per parse. A scan would be the shape this file's own history warns
    /// about: it is asked once per code panel *per layout pass*, so a document
    /// of a thousand fences would walk a thousand blocks a thousand times.
    private func codeBlock(containing range: NSRange) -> BlockDescriptor? {
        var low = 0
        var high = codeBlocks.count
        while low < high {
            let mid = low + (high - low) / 2
            if NSMaxRange(codeBlocks[mid].range) <= range.location {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < codeBlocks.count else { return nil }
        let candidate = codeBlocks[low]
        guard NSIntersectionRange(candidate.range, range).length > 0
            || NSLocationInRange(range.location, candidate.range)
        else { return nil }
        return candidate
    }

    /// The blocks whose text is code rather than prose — the same set
    /// ``BlockDecoration`` draws a code panel for.
    private static func holdsCode(_ kind: BlockKind) -> Bool {
        switch kind {
        case .codeBlock, .mermaidBlock, .mathBlock, .frontmatter: true
        default: false
        }
    }

    /// The control a click at `point` lands on, with the fragment that drew it.
    func blockControl(at point: CGPoint)
        -> (fragment: MarkdownLayoutFragment, control: BlockControl, range: NSRange)?
    {
        // Nothing to find in a document with neither a listing nor a picture,
        // which is most of them. This runs on every mouse *move*, so the
        // cheapest possible answer for the common case is worth having.
        guard !codeBlocks.isEmpty || !renderedBlocks.entries.isEmpty else { return nil }
        let origin = textContainerOrigin
        let target = CGPoint(x: point.x - origin.x, y: point.y - origin.y)

        // Asked of the fragments that draw chips, rather than of TextKit's
        // point lookup.
        //
        // `NSTextLayoutManager.textLayoutFragment(for:)` searches the container's
        // *usage bounds*, and those lag the real layout after an edit — measured
        // here at three fragments behind, with the document 843pt tall inside a
        // 900pt viewport and every fragment laid out and on screen. Any chip
        // below that stale edge came back nil: drawn, visible, and dead to the
        // pointer. Nothing about it looked wrong, which is the whole problem
        // with a control whose drawing and hit-testing are answered by
        // different mechanisms.
        //
        // Walking the chips is also the smaller search. There is one entry per
        // code panel and per picture, not one per line, and the common document
        // has none at all — which the guard above has already answered.
        var found: [(fragment: MarkdownLayoutFragment, control: BlockControl, range: NSRange)] = []
        for fragment in controlFragments.allObjects {
            // A fragment is only as wide as its own line, and the line a copy
            // chip is drawn on is a collapsed ```` ```swift ```` — four
            // hundredths of a point. So this is against what the fragment
            // *paints*, never against its frame.
            let frame = fragment.layoutFragmentFrame
            let painted = fragment.renderingSurfaceBounds.offsetBy(dx: frame.minX, dy: frame.minY)
            guard painted.contains(target) else { continue }
            let local = CGPoint(x: target.x - frame.minX, y: target.y - frame.minY)
            guard let control = fragment.control(at: local),
                let range = characterRange(of: fragment),
                // TextKit keeps fragments alive after it has stopped laying
                // them out, and a left-over one answers about the page as it
                // used to be: measured here, an orphan still sitting at the top
                // of the document claimed a click meant for the fragment that
                // replaced it. Weak references do not settle this — the object
                // is alive, it is simply no longer the one on screen — so the
                // layout is asked which fragment owns that text now.
                isInCurrentLayout(fragment)
            else { continue }
            found.append((fragment, control, range))
        }
        // Ordered by position rather than by whatever the table iterated in, so
        // that a point two chips could both claim resolves the same way twice.
        return found.min { $0.range.location < $1.range.location }

    }

    /// Whether the layout manager still lays this fragment out for its own text.
    private func isInCurrentLayout(_ fragment: MarkdownLayoutFragment) -> Bool {
        guard let manager = textLayoutManager,
            let location = fragment.textElement?.elementRange?.location
        else { return false }
        return manager.textLayoutFragment(for: location) === fragment
    }

    /// A fragment's element range, in the offsets the parse is expressed in.
    private func characterRange(of fragment: NSTextLayoutFragment) -> NSRange? {
        guard let manager = textLayoutManager,
            let element = fragment.textElement?.elementRange
        else { return nil }
        let start = manager.offset(from: manager.documentRange.location, to: element.location)
        let end = manager.offset(from: manager.documentRange.location, to: element.endLocation)
        guard start >= 0, end >= start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    /// Runs the chip at `point`, and reports whether there was one.
    ///
    /// Split out of `mouseDown` so the whole path — hit test, action,
    /// confirmation — can be exercised without synthesising an `NSEvent`. A
    /// control tested only as far as its hit test is a control whose *action*
    /// nothing has run.
    @discardableResult
    func handleControlClick(at point: CGPoint) -> Bool {
        guard let hit = blockControl(at: point) else { return false }
        perform(hit.control, on: hit.fragment, at: hit.range)
        return true
    }

    /// Runs what a chip does.
    private func perform(
        _ control: BlockControl, on fragment: MarkdownLayoutFragment, at range: NSRange
    ) {
        switch control {
        case .copy:
            // The fragment's whole range, which is the range the chip was
            // *offered* from. Asking with a bare offset instead is not the same
            // question, and the difference is a whole class of block: a fence
            // inside a list item begins after the spaces that indent it, so the
            // line starts at 198 while the block starts at 200. The offer, made
            // by intersection, found the block; the action, made from a point,
            // fell in the gap — and the chip was drawn, clicked, confirmed
            // nothing and copied nothing.
            if copyCode(in: range) { confirmCopy(on: fragment, at: range) }
        case .zoom:
            guard let block = fragment.decoration.rendered else { return }
            presentZoomViewer(for: block)
        case .toggleSource:
            guard let entry = renderedBlocks.entry(overlapping: range) else { return }
            toggleFailedBlockSource(startingAt: entry.range.location)
        }
    }

    private func presentZoomViewer(for block: RenderedBlock) {
        ContentZoomViewer.shared.present(
            block,
            documentDirectory: documentDirectory
        ) { [weak self] in
            // Asked again if the system flips while the viewer is open —
            // a bitmap rendered for one appearance is black-on-dark after
            // the other, which is exactly what the reader would report.
            guard let self else {
                if let nsAppearance = NSApp?.effectiveAppearance {
                    return (
                        NSColor.labelColor,
                        SemanticPalette.Appearance(nsAppearance: nsAppearance)
                    )
                }
                return (NSColor.labelColor, .light)
            }
            return (
                self.resolvedInk,
                SemanticPalette.Appearance(nsAppearance: self.effectiveAppearance)
            )
        }
    }

    // MARK: - Keyboard block & task actions

    /// Toggles the task checkbox on the caret's current line.
    @discardableResult
    public func toggleTaskAtCaret() -> Bool {
        guard isEditable, let line = lineRange(containing: selectedRange().location) else {
            return false
        }
        guard let marker = parsed.spans.first(where: { span in
            span.kind == .taskMarker && NSIntersectionRange(line, span.range).length > 0
        }) else { return false }
        return toggleTask(at: marker.range.location)
    }

    /// Folds or unfolds the foldable callout containing the caret.
    @discardableResult
    public func toggleCalloutFoldAtCaret() -> Bool {
        guard mode != .source, let storage = textStorage, storage.length > 0 else {
            return false
        }
        let caret = min(max(selectedRange().location, 0), storage.length - 1)
        guard let callout = parsed.blocks.first(where: { block in
            guard block.kind == .callout, (block.calloutFold ?? .fixed) != .fixed else {
                return false
            }
            return NSLocationInRange(caret, block.range)
                || (caret == NSMaxRange(block.range) && block.range.length > 0)
        }) else { return false }
        toggleCalloutFold(startingAt: callout.range.location)
        return true
    }

    /// Copies the code block containing the caret to the pasteboard.
    @discardableResult
    public func copyActiveCodeBlock() -> Bool {
        let range = NSRange(location: selectedRange().location, length: 0)
        guard copyCode(in: range) else { return false }
        if let block = codeBlock(containing: range) {
            for fragment in controlFragments.allObjects
            where fragment.offersCopy && isInCurrentLayout(fragment) {
                if let fragmentRange = characterRange(of: fragment),
                    NSIntersectionRange(fragmentRange, block.range).length > 0
                {
                    confirmCopy(on: fragment, at: fragmentRange)
                    break
                }
            }
        }
        return true
    }

    /// Opens the rendered block (diagram, formula, image, or embed) at the caret
    /// in the zoom viewer.
    @discardableResult
    public func zoomActiveRenderedBlock() -> Bool {
        guard ContentZoomViewer.isAvailable,
            let entry = renderedBlockEntryAtCaret()
        else { return false }
        switch entry.content.kind {
        case .htmlComment:
            return false
        case .htmlFlow(let flow):
            guard flow.images.count == 1 else { return false }
        case .math, .diagram, .image, .noteEmbed:
            break
        }
        presentZoomViewer(for: entry.content)
        return true
    }

    /// Toggles a failed rendered block at the caret between its failure banner
    /// and its editable code panel.
    @discardableResult
    public func toggleFailedBlockSourceAtCaret() -> Bool {
        guard mode != .source, let entry = renderedBlockEntryAtCaret() else { return false }
        guard Self.supportsSourceToggle(entry.content) else { return false }
        if toggledFailedBlocks.contains(entry.range.location) {
            toggleFailedBlockSource(startingAt: entry.range.location)
            return true
        }
        // Only toggle into source if the block actually failed to render.
        if let manager = textLayoutManager {
            var hasFailure = false
            manager.enumerateTextLayoutFragments(from: manager.documentRange.location) { fragment in
                guard let fragment = fragment as? MarkdownLayoutFragment,
                    self.isInCurrentLayout(fragment),
                    let fragmentRange = self.characterRange(of: fragment),
                    NSIntersectionRange(fragmentRange, entry.range).length > 0
                else { return true }
                if fragment.renderFailure != nil {
                    hasFailure = true
                    return false
                }
                return true
            }
            guard hasFailure else { return false }
        }
        toggleFailedBlockSource(startingAt: entry.range.location)
        return true
    }

    private func renderedBlockEntryAtCaret() -> RenderedBlocks.Entry? {
        let caret = selectedRange().location
        let probe = NSRange(location: caret, length: 0)
        if let entry = renderedBlocks.entry(overlapping: probe) {
            return entry
        }
        if let line = lineRange(containing: caret),
            let entry = renderedBlocks.entry(overlapping: line)
        {
            return entry
        }
        return nil
    }

    /// Puts the code of the block containing `offset` on the pasteboard.
    ///
    /// Public because it is the *action*, not the chip: it is worth reaching
    /// from a menu or a shortcut later, and a control whose behaviour lives
    /// only inside a mouse handler cannot be.
    ///
    /// The pasteboard is left alone when there is nothing to copy. Clearing it
    /// to write an empty string would throw away whatever the reader had
    /// already put there, in answer to a click that did nothing.
    @discardableResult
    public func copyCodeBlock(at offset: Int) -> Bool {
        copyCode(in: NSRange(location: offset, length: 0))
    }

    /// Copies the code of the block `range` falls in.
    ///
    /// Range-based rather than point-based so that a caller which *found* a
    /// block by intersection can act on the same block it found. See the note
    /// in ``perform(_:on:at:)``.
    @discardableResult
    func copyCode(in range: NSRange) -> Bool {
        guard let text = textStorage?.string as NSString?,
            let block = codeBlock(containing: range)
        else { return false }
        let code = CodeBlockSource.copyText(of: block, in: parsed, text: text)
        guard !code.isEmpty else { return false }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(code, forType: .string)
    }

    /// Shows the copy chip's tick, and takes it away again.
    private func confirmCopy(on fragment: MarkdownLayoutFragment, at range: NSRange) {
        // The previous confirmation goes first, chip and all. Cancelling its
        // timer is not enough: the timer is the only thing that would have
        // unticked that chip, so cancelling it alone is what left the tick
        // there for good.
        clearCopyConfirmation()
        confirmedCopyLine = range
        confirmedCopyFragment = fragment
        fragment.copyConfirmed = true
        redraw(fragment)

        copyConfirmation = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.copyConfirmationSeconds))
            guard !Task.isCancelled, let self else { return }
            self.clearCopyConfirmation()
        }
    }

    /// Takes the confirmation off the chip showing it, and forgets the line.
    ///
    /// Both halves matter. The line is what a fragment rebuilt later reads to
    /// decide whether to draw the tick, and the fragment is what is on screen
    /// now — clearing only the line repaints nothing.
    func clearCopyConfirmation() {
        copyConfirmation?.cancel()
        copyConfirmation = nil
        confirmedCopyLine = nil
        if let fragment = confirmedCopyFragment {
            confirmedCopyFragment = nil
            guard fragment.copyConfirmed else { return }
            fragment.copyConfirmed = false
            redraw(fragment)
        }
    }

    /// Repaints one fragment, and nothing else.
    private func redraw(_ fragment: MarkdownLayoutFragment) {
        let frame = fragment.layoutFragmentFrame
        let origin = textContainerOrigin
        setNeedsDisplay(
            fragment.renderingSurfaceBounds.offsetBy(
                dx: frame.minX + origin.x, dy: frame.minY + origin.y))
    }

    // MARK: - Hover

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let controlTracking { removeTrackingArea(controlTracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [
                .mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow,
                .inVisibleRect,
            ],
            owner: self)
        addTrackingArea(area)
        controlTracking = area
    }

    public override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updateHover(at: nil)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeScrolling()
        if window != nil {
            needsLayout = true
            needsDisplay = true
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
        needsDisplay = true
    }

    /// Watches the viewport so hover can be re-tested when the page moves.
    private func observeScrolling() {
        NotificationCenter.default.removeObserver(
            self, name: NSView.boundsDidChangeNotification, object: nil)
        guard let clip = enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(viewportDidScroll),
            name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func viewportDidScroll() {
        refreshHover()
        _ = resolveVisibleFragmentsForCurrentWidth(onlyStale: true)
        resolveVisibleInlineMathForCurrentWidth()
    }

    /// Re-tests what is under a pointer that has not moved.
    ///
    /// Scrolling moves the page beneath a stationary pointer and AppKit reports
    /// no mouse event for it, so a chip scrolled out from under the pointer
    /// stayed lit — and, because the hover state is what puts the arrow cursor
    /// up, the pointer stayed an arrow over ordinary text until it was moved.
    func refreshHover() {
        guard let window else { return updateHover(at: nil) }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        updateHover(at: visibleRect.contains(point) ? point : nil)
    }

    /// Keeps the pointer from being an I-beam over something that is not text.
    ///
    /// Both halves are needed. The tracking area's `cursorUpdate` is what AppKit
    /// consults when the pointer enters, and setting the cursor in `mouseMoved`
    /// is what corrects it as the pointer crosses a chip without leaving the
    /// view — the text view's own cursor rects cover the whole surface, and
    /// nothing else would take the I-beam back off.
    public override func cursorUpdate(with event: NSEvent) {
        if hoveredControl != nil {
            NSCursor.arrow.set()
        } else if hoveredHTMLFlowLink {
            NSCursor.pointingHand.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    /// Lights the chip under the pointer, and puts out the one that was.
    func updateHover(at point: CGPoint?) {
        let flowHref = point.flatMap { htmlFlowHref(at: $0) }
        let flowOpens = flowHref.flatMap(HTMLFlowLink.openableURL) != nil
            && htmlFlowClickOpens(flags: NSEvent.modifierFlags)
        if let flowHref, flowOpens {
            onHoveredLinkChanged?(flowHref)
        } else if let point, let storage = textStorage, storage.length > 0 {
            let charIndex = characterIndexForInsertion(at: point)
            if charIndex >= 0 && charIndex < storage.length {
                if let linkAttr = storage.attribute(.link, at: charIndex, effectiveRange: nil) {
                    let dest: String
                    if let url = linkAttr as? URL {
                        dest = url.absoluteString
                    } else if let str = linkAttr as? String {
                        dest = str
                    } else {
                        dest = "\(linkAttr)"
                    }
                    onHoveredLinkChanged?(dest)
                } else {
                    onHoveredLinkChanged?(nil)
                }
            } else {
                onHoveredLinkChanged?(nil)
            }
        } else {
            onHoveredLinkChanged?(nil)
        }
        hoveredHTMLFlowLink = flowOpens && point != nil

        let hit = point.flatMap { blockControl(at: $0) }
        if hoveredHTMLFlowLink, hit == nil {
            NSCursor.pointingHand.set()
        }
        guard hit?.control != hoveredControl || hit?.fragment !== hoveredControlFragment else {
            return
        }

        if let previous = hoveredControlFragment {
            previous.hoveredControl = nil
            redraw(previous)
        }
        hoveredControlFragment = hit?.fragment
        hoveredControl = hit?.control
        if let fragment = hit?.fragment {
            fragment.hoveredControl = hit?.control
            redraw(fragment)
            NSCursor.arrow.set()
        }
    }
    #endif

    // MARK: - Editing Engine & Formatting

    #if !MARKDEV_QUICKLOOK
    /// Applies a Markdown formatting command through AppKit's undo-tracked
    /// text change pipeline.
    @discardableResult
    public func applyFormat(_ action: MarkdownFormatAction) -> Bool {
        // A menu shortcut reaches the focused pane's editor wherever the
        // keyboard is — ⌘B typed into the sidebar filter or the palette field
        // would otherwise rewrite a note the reader is not typing in.
        guard hasKeyboardFocus else { return false }
        guard isEditable, mode != .reading, let storage = textStorage else { return false }
        let result = MarkdownEditingEngine.apply(
            action, to: storage.string, selection: selectedRange(), parsed: parsed)
        return applyEditingResult(result)
    }

    /// Whether Return and Tab may rewrite the document from its structure.
    ///
    /// In plain-text fallback there is no parse: `parsed` is empty, so the
    /// engine cannot tell a list from a code fence that merely contains
    /// `- `, and would indent or continue lines inside a fence. Fallback is
    /// plain text, and the keys behave as plain text.
    private var acceptsStructuralEditing: Bool {
        isEditable && mode != .reading && !isInPlainTextFallback
    }

    public override func insertTab(_ sender: Any?) {
        if acceptsStructuralEditing, let storage = textStorage,
            let result = MarkdownEditingEngine.handleTab(
                in: storage.string, selection: selectedRange(), parsed: parsed, forward: true),
            applyEditingResult(result)
        {
            return
        }
        super.insertTab(sender)
    }

    public override func insertBacktab(_ sender: Any?) {
        if acceptsStructuralEditing, let storage = textStorage,
            let result = MarkdownEditingEngine.handleTab(
                in: storage.string, selection: selectedRange(), parsed: parsed, forward: false),
            applyEditingResult(result)
        {
            return
        }
        super.insertBacktab(sender)
    }

    public override func insertNewline(_ sender: Any?) {
        if acceptsStructuralEditing, let storage = textStorage,
            let result = MarkdownEditingEngine.handleNewline(
                in: storage.string, selection: selectedRange(), parsed: parsed),
            applyEditingResult(result)
        {
            return
        }
        super.insertNewline(sender)
    }

    @discardableResult
    private func applyEditingResult(_ result: MarkdownEditResult) -> Bool {
        guard let storage = textStorage else { return false }
        if let replacementRange = result.replacementRange {
            guard isEditable, mode != .reading else { return false }
            guard shouldChangeText(in: replacementRange, replacementString: result.replacementText)
            else { return false }
            storage.replaceCharacters(in: replacementRange, with: result.replacementText)
            didChangeText()
        }
        let clampedLocation = min(max(result.selectedRange.location, 0), storage.length)
        let clampedLength = min(
            max(result.selectedRange.length, 0), storage.length - clampedLocation)
        setSelectedRange(NSRange(location: clampedLocation, length: clampedLength))
        return true
    }
    #endif

    // MARK: - Accessibility & Focus Ring

    /// Exposes the shared ``DocumentAccessibilityIndex`` tree as live
    /// `NSAccessibilityElement` children across Live Preview, Reading Mode,
    /// Peek, and Quick Look.
    public override func accessibilityChildren() -> [Any]? {
        let base = super.accessibilityChildren() ?? []
        let indexed = accessibilityIndexElements()
        guard !indexed.isEmpty else { return base.isEmpty ? nil : base }
        return base + indexed
    }

    /// Draws a high-contrast, zoom-aware focus ring over the currently focused
    /// interactive document element when keyboard element focus is active.
    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawInteractiveFocusRing(in: dirtyRect)
    }
}

extension MarkdownTextView {
    /// Works out what has to be drawn in place of the syntax this fragment
    /// hides — a fence's language, an alert's flavour, a list item's bullet.
    ///
    /// Resolved here rather than in ``BlockDecoration``, because it is not a
    /// question about the parse: it asks what is *collapsed right now*, which
    /// changes with the caret. While the caret is in the block its ```` ``` ````
    /// and its `- ` are on screen already, and drawing a stand-in beside them
    /// would state the same thing twice.
    func resolveCollapsedSyntax(for fragment: MarkdownLayoutFragment, at range: NSRange) {
        guard let text = textStorage?.string as NSString? else { return }
        let opensWithHiddenLine = hiddenRanges.hidesWholeLine(at: range.location, in: text)

        switch fragment.decoration {
        case .code(let edge, let language):
            if edge.roundsTop, opensWithHiddenLine, let language, !language.isEmpty {
                fragment.blockLabel = language.uppercased()
            }
        case .callout(let kind, let edge):
            if edge.roundsTop, opensWithHiddenLine {
                fragment.blockLabel = calloutLabel(kind: kind, at: range)
            }
            // A callout is a *container*, and the label names the callout
            // rather than the line — so a fragment can owe both stand-ins at
            // once. Falling out of the switch here instead meant a list inside
            // a callout kept its `- ` hidden and drew nothing in its place,
            // the same stack of indented sentences a quoted list showed. A
            // task item is unaffected: `BlockDecoration` resolves those before
            // the innermost-block search, so one arrives as `.task` and takes
            // the checkbox branch rather than this one.
            fragment.listMarker = listMarker(forFragmentAt: range, in: text)
        case .task:
            // The checkbox is the stand-in; a bullet beside it would be a
            // second marker for one item. An Obsidian status (`[/]`, `[-]`)
            // rides in the marker's data above the checked bit.
            if let marker = parsed.taskMarker(overlapping: range), marker.data >> 8 > 0,
                let scalar = Unicode.Scalar(marker.data >> 8)
            {
                fragment.taskStatus = Character(scalar)
            }
        case .frontmatter:
            break
        default:
            fragment.listMarker = listMarker(forFragmentAt: range, in: text)
        }
    }

    /// Flavour, plus an authored title when the alert wrote one on the same line.
    private func calloutLabel(kind: CalloutKind, at range: NSRange) -> String {
        let block = parsed.blocks.first {
            $0.kind == .callout && NSIntersectionRange($0.range, range).length > 0
        }
        // A foldable callout says so, and which way it currently sits.
        var fold = ""
        if let block, (block.calloutFold ?? .fixed) != .fixed {
            fold = isCalloutFolded(block) ? " ▸" : " ▾"
        }
        let name = "\(kind.symbol) \(kind.title)"
        if let title = block?.info.map(CalloutKind.plainTitle), !title.isEmpty {
            return "\(name) \(title)\(fold)"
        }
        return name + fold
    }

    /// The bullet or number for a list item opening at this fragment.
    ///
    /// `nil` unless the fragment holds the item's *first* line and that line's
    /// marker is collapsed: a wrapped item's later lines carry no marker, and
    /// a revealed item is showing its own `- ` already.
    private func listMarker(forFragmentAt range: NSRange, in text: NSString) -> String? {
        guard let index = listItemIndex(startingIn: range) else { return nil }
        let item = listItems[index]

        // Read the marker from where the *item* starts, not where its line
        // does. Everything between the two belongs to a container: `> ` for a
        // quote or a callout, indentation for a nested list. Scanning from the
        // line start meant the first character seen inside a quote was `>`,
        // which is not a list marker, so no bullet was drawn at all — and a
        // list whose `- ` is hidden with nothing in its place renders as a
        // stack of indented sentences, which is precisely the outcome
        // `RevealPolicy.markersRequiringReplacement` exists to forbid.
        let line = text.lineRange(for: NSRange(location: item.range.location, length: 0))
        let content = HiddenRanges.contentRange(of: line, in: text)
        let start = max(content.location, item.range.location)
        guard start < NSMaxRange(content) else { return nil }
        // The marker as written, so `7.` stays 7 and `*` still nests like `-`.
        let source = text.substring(
            with: NSRange(location: start, length: NSMaxRange(content) - start))
        guard let written = Self.writtenListMarker(in: source) else { return nil }

        // Leading indentation is spaces and tabs, so its character count is
        // also its length in the UTF-16 units storage is indexed by.
        let indent = source.prefix { $0 == " " || $0 == "\t" }.count
        let marker = NSRange(location: start + indent, length: (written as NSString).length)
        guard hiddenRanges.covers(marker) else { return nil }

        if written.first?.isNumber == true { return written }
        // The glyph follows how many lists deep the item is, the way a printed
        // list does — counted from the items enclosing it, not from `depth`.
        let level = index < listItemLevels.count ? listItemLevels[index] : 0
        return Self.bullets[level % Self.bullets.count]
    }

    /// Enclosing-item count for every item, in one pass.
    ///
    /// Items are in document order and properly nested, so an item's level is
    /// the number of items still open when it starts.
    private static func nestingLevels(of items: [BlockDescriptor]) -> [Int] {
        var levels: [Int] = []
        levels.reserveCapacity(items.count)
        var openEnds: [Int] = []
        for item in items {
            while let last = openEnds.last, last <= item.range.location {
                openEnds.removeLast()
            }
            levels.append(openEnds.count)
            openEnds.append(NSMaxRange(item.range))
        }
        return levels
    }

    /// The first list item beginning inside `range`, found by binary search.
    ///
    /// Items nest, so two can begin at the same offset — `- - a` opens an
    /// outer item and an inner one on one line. The outer one is taken,
    /// because the marker read off that line is the outer one's.
    private func listItemIndex(startingIn range: NSRange) -> Int? {
        var low = 0
        var high = listItems.count
        while low < high {
            let mid = low + (high - low) / 2
            if listItems[mid].range.location < range.location {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < listItems.count,
            listItems[low].range.location < NSMaxRange(range)
        else { return nil }
        return low
    }

    /// Bullets by nesting level, filled then hollow then square — the
    /// convention a reader already knows from print and from HTML.
    private static let bullets = ["•", "◦", "▪"]

    /// The literal marker at the head of a list item's line, if there is one.
    private static func writtenListMarker(in line: String) -> String? {
        let body = line.drop { $0 == " " || $0 == "\t" }
        guard let first = body.first else { return nil }
        if first == "-" || first == "*" || first == "+" { return String(first) }
        guard first.isNumber else { return nil }
        let digits = body.prefix { $0.isNumber }
        let rest = body.dropFirst(digits.count)
        guard let delimiter = rest.first, delimiter == "." || delimiter == ")" else { return nil }
        return String(digits) + String(delimiter)
    }

    /// Renders a fragment's replacement content, if it has any.
    ///
    /// Formulas and raster images are resolved here, on the main actor.
    /// A vector or a diagram that is not cached reserves its band and finishes
    /// on ``RichContentRenderer``'s raster lane; the fragment paints that band
    /// until the bitmap arrives. TextKit may ask a fragment for metrics from
    /// anywhere, so the fragment only ever holds the finished values.
    func resolveRenderedContent(for fragment: MarkdownLayoutFragment) {
        fragment.htmlFlow = nil
        #if !MARKDEV_QUICKLOOK
        htmlFlowFragments.remove(fragment)
        #endif
        guard let block = fragment.decoration.rendered else {
            fragment.renderedContent = nil
            fragment.renderFailure = nil
            fragment.renderPending = false
            fragment.rasterTicket = 0
            return
        }

        if case .htmlComment = block.kind {
            fragment.renderedContent = nil
            fragment.renderFailure = nil
            return
        }

        if case .htmlFlow(let flow) = block.kind {
            fragment.renderFailure = nil
            fragment.renderedContent = nil
            var layout: HTMLFlowLayout!
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layout = HTMLFlowLayout.make(
                    flow: flow,
                    columnWidth: renderContext.width,
                    directory: documentDirectory,
                    theme: theme,
                    ink: resolvedInk,
                    appearance: effectiveAppearance)
            }
            fragment.htmlFlow = layout
            fragment.renderedContent = layout.primaryImage
            #if !MARKDEV_QUICKLOOK
            if !layout.links.isEmpty { htmlFlowFragments.add(fragment) }
            #endif
            return
        }

        #if MARKDEV_QUICKLOOK
        fragment.renderPending = false
        fragment.rasterTicket = 0
        applyRasterResult(
            RichContentRenderer.shared.render(renderRequest(for: block)), to: fragment)
        #else
        switch RichContentRenderer.shared.scheduleRaster(renderRequest(for: block)) {
        case .immediate(let result):
            fragment.renderPending = false
            fragment.rasterTicket = 0
            applyRasterResult(result, to: fragment)
        case .pending(let ticket):
            fragment.renderPending = true
            fragment.rasterTicket = ticket.id
            fragment.renderedContent = ticket.placeholder
            fragment.renderFailure = nil
            let token = ticket.id
            Task { @MainActor [weak self, weak fragment] in
                let result = await RichContentRenderer.shared.finish(ticket)
                guard let self, let fragment else { return }
                guard fragment.rasterTicket == token else { return }
                guard self.isInCurrentLayout(fragment) else { return }
                let heightBefore = fragment.contentHeight
                fragment.renderPending = false
                self.applyRasterResult(result, to: fragment)
                if let range = fragment.sourceCharacterRange {
                    self.resolveControls(for: fragment, at: range)
                }
                if abs(fragment.contentHeight - heightBefore) > 0.5 {
                    self.textLayoutManager?.invalidateLayout(for: fragment.rangeInElement)
                } else {
                    self.needsDisplay = true
                }
            }
        }
        #endif
    }

    /// Writes a finished render onto `fragment`. Alt text, when the block
    /// has any, is how this surface presents a failure — the cache holds the
    /// failure itself.
    private func applyRasterResult(
        _ result: Result<RenderedContent, RenderFailure>,
        to fragment: MarkdownLayoutFragment
    ) {
        switch result {
        case .success(let content):
            fragment.renderedContent = content
            fragment.renderFailure = nil
        case .failure(let failure):
            fragment.renderedContent = nil
            fragment.renderPending = false
            // Alt text is the author's own description; showing it beats a
            // bare file name the reader cannot place. Applied here rather than
            // inside the renderer because it is how this surface *presents* a
            // failure — the cache holds the failure itself, so the prefetcher
            // and the fragment still share one answer.
            if case .image(let alt) = fragment.decoration.rendered?.kind, !alt.isEmpty {
                fragment.renderFailure = RenderFailure(reason: "\(alt) — \(failure.reason)")
            } else {
                fragment.renderFailure = failure
            }
        }
    }

    /// What it takes to draw `block` in this view, right now.
    ///
    /// The one place the view's geometry and palette become render parameters.
    /// The prefetcher warms against the same value, and the render cache is
    /// keyed on all of it — so a second, subtly different derivation here
    /// would not draw anything wrong, it would quietly make every warmed entry
    /// a miss.
    func renderRequest(for block: RenderedBlock) -> RenderRequest {
        RenderRequest(block: block, directory: documentDirectory, context: renderContext)
    }

    /// The width, appearance, backing scale, and ink content is rendered against.
    public var renderContext: RenderContext {
        let scale = window?.backingScaleFactor ?? windowlessScale
            ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let appearance = SemanticPalette.Appearance(nsAppearance: effectiveAppearance)
        return RenderContext(
            // The column the content has to fit, minus the panel's own padding,
            // quantised — see `renderWidth(for:)`.
            width: Self.renderWidth(for: bounds.width - theme.insets.width * 2 - 32),
            dark: appearance.isDark,
            highContrast: appearance.isHighContrast,
            mathFontSize: theme.bodyFont.pointSize * 1.25,
            textColor: resolvedInk,
            scale: scale)
    }

    /// The document's ink, resolved to a concrete colour *against this view's
    /// appearance*.
    ///
    /// Rendering must never see the dynamic `theme.textColor`. A bitmap is
    /// typeset during a layout pass — where `NSAppearance.current` is
    /// whatever AppKit last set, at launch often nothing — or inside a
    /// throwaway label that inherits the *process* appearance. Both are only
    /// ever coincidentally this view's answer; measured here, an aqua view
    /// under a dark process baked white ink into its formulas. Resolving once
    /// here also makes the render cache key deterministic, since it packs
    /// exactly these components.
    var resolvedInk: NSColor {
        var ink = theme.textColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if let resolved = theme.textColor.usingColorSpace(.sRGB) { ink = resolved }
        }
        return ink
    }

    /// The width pictures are rendered against, for a column of `column`.
    ///
    /// Quantised, because the render cache is keyed on this and every distinct
    /// value is a fresh render of *every* picture in the document — a diagram
    /// laid out again, an SVG rasterised again. The column changes with every
    /// step of a window resize, so the raw value means a document full of
    /// pictures re-renders continuously while the window is being dragged, on
    /// the main actor.
    ///
    /// Rounded **down**, never up: a picture is measured against the width it
    /// is given, so rounding up would let one overrun the column it has to fit
    /// in. What it costs is at most ``renderWidthStep`` points of unused
    /// margin on the widest pictures; what it buys is that a resize crosses a
    /// handful of widths instead of hundreds.
    static func renderWidth(for column: CGFloat) -> CGFloat {
        let step = renderWidthStep
        guard column.isFinite, column > minimumRenderWidth else { return minimumRenderWidth }
        return max(minimumRenderWidth, (column / step).rounded(.down) * step)
    }

    static let renderWidthStep: CGFloat = 16
    /// The narrowest column pictures are rendered for. A pane can be dragged
    /// narrower than this; a picture drawn for it would be a stamp.
    static let minimumRenderWidth: CGFloat = 120

    #if MARKDEV_QUICKLOOK
    /// Quick Look renders only what TextKit asks for. It does not compile the
    /// editor's background task/queue surface into the extension process.
    public func prefetchRenderedContent() {}
    #else
    /// Warms every picture in the document, not only the ones on screen.
    ///
    /// Cheap to call from anywhere the geometry might have settled: it does
    /// nothing at all unless the parse, the column, the appearance or the
    /// document's directory has changed since the last warm, which is what
    /// lets it hang off `viewWillDraw`.
    ///
    /// Skipped without a window. A view built to measure something, or one
    /// under test, has no reader to smooth a scroll for, and spending the
    /// shared cache's budget on it takes room from a window that has.
    public func prefetchRenderedContent() {
        // Not guarded on there being anything to draw: a document that has
        // *stopped* having pictures — the last diagram deleted, or a note
        // replaced by a plainer one — still has to say so, or the queue goes
        // on warming what the reader no longer has open.
        guard window != nil else { return }
        let context = renderContext
        guard context.width > 1 else { return }

        let geometry = PrefetchGeometry(
            width: context.width.rounded(), dark: context.dark, directory: documentDirectory)
        if geometry == warmedGeometry, warmsTheSameContentAsLastTime() { return }

        warmedGeometry = geometry
        warmedContents = renderedBlocks.entries.map(\.content)
        contentPrefetcher.warmDocument(
            warmedContents.flatMap(\.prefetchUnits),
            owner: contentPrefetchOwner,
            in: documentDirectory,
            using: context)
    }

    /// Binds this mounted view to the stable identity its split owns.
    func setContentPrefetchOwner(_ owner: ContentPrefetcher.Owner) {
        guard owner != contentPrefetchOwner else { return }
        contentPrefetcher.cancel(owner: contentPrefetchOwner)
        contentPrefetchOwner = owner
        warmedGeometry = nil
        warmedContents = []
        prefetchRenderedContent()
    }

    /// Retires only this view's speculative work during dismantle.
    func cancelContentPrefetching() {
        contentPrefetcher.cancel(owner: contentPrefetchOwner)
        warmedGeometry = nil
        warmedContents = []
    }

    /// Whether this parse's pictures are the ones already queued.
    ///
    /// Written as a walk rather than as `map(\.content) == warmedContents`
    /// because the answer is nearly always yes, and the point is to allocate
    /// nothing on the keystroke path to find that out.
    private func warmsTheSameContentAsLastTime() -> Bool {
        let entries = renderedBlocks.entries
        guard entries.count == warmedContents.count else { return false }
        for index in entries.indices where entries[index].content != warmedContents[index] {
            return false
        }
        return true
    }
    #endif
}

// MARK: - Document Accessibility Bridge & Keyboard Focus

extension MarkdownTextView {
    /// Coalesces `.layoutChanged` accessibility notifications to avoid flooding
    /// the main thread during typing, zooming, or scrolling.
    func scheduleAccessibilityLayoutNotification() {
        guard !accessibilityLayoutNotificationScheduled else { return }
        accessibilityLayoutNotificationScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.accessibilityLayoutNotificationScheduled = false
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    /// Returns cached `DocumentAccessibilityElement` wrappers for the current
    /// ``accessibilityIndex``.
    func accessibilityIndexElements() -> [DocumentAccessibilityElement] {
        let index = accessibilityIndex
        if let cached = cachedAccessibilityElements {
            return cached
        }
        let elements = index.nodes.map { node in
            DocumentAccessibilityElement(node: node, textView: self, parent: self)
        }
        cachedAccessibilityElements = elements
        return elements
    }

    /// Resolves the view-coordinate rectangle of `node` lazily through
    /// `NSTextLayoutManager` without forcing full-document layout.
    public func accessibilityViewRect(for node: DocumentAccessibilityIndex.Node) -> CGRect? {
        guard let manager = textLayoutManager else { return nil }
        let documentLength = textStorage?.length ?? 0
        let clampedOffset = min(max(node.range.location, 0), documentLength)
        guard let location = manager.location(
            manager.documentRange.location, offsetBy: clampedOffset),
            let fragment = manager.textLayoutFragment(for: location) as? MarkdownLayoutFragment
        else { return nil }

        let origin = textContainerOrigin
        let frame = fragment.layoutFragmentFrame
        let fragmentOffsetX = frame.minX + origin.x
        let fragmentOffsetY = frame.minY + origin.y

        switch node.kind {
        case .task:
            if let box = fragment.checkboxRect {
                return box.offsetBy(dx: fragmentOffsetX, dy: fragmentOffsetY)
            }
            return frame.offsetBy(dx: origin.x, dy: origin.y)

        case .blockControl(let control, _):
            if let rect = fragment.controlRects.first(where: { $0.control == control })?.rect {
                return rect.offsetBy(dx: fragmentOffsetX, dy: fragmentOffsetY)
            }
            return frame.offsetBy(dx: origin.x, dy: origin.y)

        case .htmlTableRow(let rowIndex):
            if let rows = fragment.htmlFlow?.tableRows, rows.indices.contains(rowIndex) {
                return rows[rowIndex].rect.offsetBy(
                    dx: fragmentOffsetX + MarkdownLayoutFragment.Metrics.blockPadding,
                    dy: fragmentOffsetY + fragment.contentTop)
            }
            return frame.offsetBy(dx: origin.x, dy: origin.y)

        case .htmlTableCell(let rowIndex, let columnIndex, _):
            if let rows = fragment.htmlFlow?.tableRows,
                rows.indices.contains(rowIndex),
                rows[rowIndex].cells.indices.contains(columnIndex)
            {
                return rows[rowIndex].cells[columnIndex].offsetBy(
                    dx: fragmentOffsetX + MarkdownLayoutFragment.Metrics.blockPadding,
                    dy: fragmentOffsetY + fragment.contentTop)
            }
            return frame.offsetBy(dx: origin.x, dy: origin.y)

        case .htmlLink(let href, let linkIndex):
            if let links = fragment.htmlFlow?.links {
                let target: HTMLFlowLayout.LinkTarget?
                if links.indices.contains(linkIndex) {
                    target = links[linkIndex]
                } else {
                    target = links.first { $0.href == href }
                }
                if let target {
                    return target.rect.offsetBy(
                        dx: fragmentOffsetX + MarkdownLayoutFragment.Metrics.blockPadding,
                        dy: fragmentOffsetY + fragment.contentTop)
                }
            }
            return frame.offsetBy(dx: origin.x, dy: origin.y)

        case .diagram, .math, .image:
            if let contentRect = fragment.renderedContentRect {
                return contentRect.offsetBy(dx: fragmentOffsetX, dy: fragmentOffsetY)
            }
            return frame.offsetBy(dx: origin.x, dy: origin.y)

        case .callout, .codeBlock, .noteEmbed, .htmlTable, .htmlFlow:
            let decoration = fragment.decorationRect
            if !decoration.isEmpty {
                return decoration.offsetBy(dx: fragmentOffsetX, dy: fragmentOffsetY)
            }
            return frame.offsetBy(dx: origin.x, dy: origin.y)
        }
    }

    /// Resolves `node`'s frame in screen coordinates when mounted in a window,
    /// or view coordinates when exercised headlessly in tests.
    func accessibilityScreenFrame(for node: DocumentAccessibilityIndex.Node) -> NSRect {
        guard let viewRect = accessibilityViewRect(for: node) else { return .zero }
        guard window != nil else { return viewRect }
        return NSAccessibility.screenRect(fromView: self, rect: viewRect)
    }

    /// Moves keyboard focus to the next interactive document element.
    @discardableResult
    public func focusNextInteractiveElement() -> DocumentAccessibilityIndex.Node? {
        let index = accessibilityIndex
        let node = focusManager.focusNext(in: index, fromOffset: selectedRange().location)
        handleInteractiveFocusChange(to: node)
        return node
    }

    /// Moves keyboard focus to the previous interactive document element.
    @discardableResult
    public func focusPreviousInteractiveElement() -> DocumentAccessibilityIndex.Node? {
        let index = accessibilityIndex
        let node = focusManager.focusPrevious(in: index, fromOffset: selectedRange().location)
        handleInteractiveFocusChange(to: node)
        return node
    }

    /// Focuses a specific interactive node by identifier.
    public func focusInteractiveNode(id: DocumentAccessibilityIndex.NodeID) {
        let index = accessibilityIndex
        let node = focusManager.focus(id: id, in: index)
        handleInteractiveFocusChange(to: node)
    }

    /// Exits interactive element focus mode and removes the focus ring.
    public func clearInteractiveFocus() {
        guard focusManager.isActive else { return }
        focusManager.clearFocus()
        needsDisplay = true
    }

    /// Activates the currently focused interactive document element.
    @discardableResult
    public func activateFocusedInteractiveElement() -> Bool {
        guard let node = focusManager.focusedNode(in: accessibilityIndex) else { return false }
        return performAccessibilityAction(for: node)
    }

    /// Executes the semantic action for `node`, respecting read-only and
    /// `#if MARKDEV_QUICKLOOK` compile-time guards.
    @discardableResult
    public func performAccessibilityAction(for node: DocumentAccessibilityIndex.Node) -> Bool {
        #if MARKDEV_QUICKLOOK
        return false
        #else
        guard node.isActionable else { return false }
        switch node.kind {
        case .task:
            guard mode != .reading else { return false }
            return toggleTask(at: node.range.location)

        case .callout(_, _, let foldable, _):
            guard foldable, mode != .source else { return false }
            toggleCalloutFold(startingAt: node.range.location)
            let isNowFolded = parsed.blocks.first {
                $0.kind == .callout && $0.range.location == node.range.location
            }.map { isCalloutFolded($0) } ?? false
            NSAccessibility.post(
                element: self,
                notification: .announcementRequested,
                userInfo: [
                    NSAccessibility.NotificationUserInfoKey.announcement:
                        isNowFolded ? "Collapsed" : "Expanded",
                    NSAccessibility.NotificationUserInfoKey.priority:
                        NSAccessibilityPriorityLevel.high.rawValue,
                ])
            return true

        case .blockControl(let control, let blockRange):
            switch control {
            case .copy:
                guard copyCode(in: blockRange) else { return false }
                if let manager = textLayoutManager,
                    let loc = manager.location(
                        manager.documentRange.location,
                        offsetBy: min(max(blockRange.location, 0), textStorage?.length ?? 0)),
                    let fragment = manager.textLayoutFragment(for: loc) as? MarkdownLayoutFragment
                {
                    confirmCopy(on: fragment, at: blockRange)
                }
                NSAccessibility.post(
                    element: self,
                    notification: .announcementRequested,
                    userInfo: [
                        NSAccessibility.NotificationUserInfoKey.announcement: "Copied code",
                        NSAccessibility.NotificationUserInfoKey.priority:
                            NSAccessibilityPriorityLevel.high.rawValue,
                    ])
                return true

            case .zoom:
                guard let entry = renderedBlocks.entry(overlapping: blockRange) else { return false }
                presentZoomViewer(for: entry.content)
                return true

            case .toggleSource:
                guard let entry = renderedBlocks.entry(overlapping: blockRange) else { return false }
                toggleFailedBlockSource(startingAt: entry.range.location)
                return true
            }

        case .htmlLink(let href, _):
            guard let url = HTMLFlowLink.openableURL(href) else { return false }
            NSWorkspace.shared.open(url)
            return true

        default:
            return false
        }
        #endif
    }

    #if !MARKDEV_QUICKLOOK
    /// Toggles the focused task checkbox, or the task checkbox on the caret's line.
    @discardableResult
    public func toggleTaskAtCaretOrFocus() -> Bool {
        guard mode != .reading else { return false }
        if let focused = focusManager.focusedNode(in: accessibilityIndex),
            case .task = focused.kind
        {
            return toggleTask(at: focused.range.location)
        }
        return toggleTaskAtCaret()
    }

    /// Runs the primary action on the focused interactive element, or on the
    /// interactive block/task containing the caret.
    @discardableResult
    public func runBlockActionAtCaretOrFocus() -> Bool {
        if focusManager.isActive {
            return activateFocusedInteractiveElement()
        }
        let caret = selectedRange().location
        let index = accessibilityIndex
        if let taskNode = index.interactiveNodes.first(where: { node in
            guard case .task = node.kind,
                let line = lineRange(containing: caret)
            else { return false }
            return NSIntersectionRange(node.range, line).length > 0
        }) {
            return performAccessibilityAction(for: taskNode)
        }
        if let matching = index.interactiveNodes.first(where: { node in
            NSLocationInRange(caret, node.range)
                || (node.range.length > 0 && caret == NSMaxRange(node.range))
        }) {
            return performAccessibilityAction(for: matching)
        }
        return false
    }
    #endif

    private func handleInteractiveFocusChange(to node: DocumentAccessibilityIndex.Node?) {
        if let node {
            scrollRangeToVisible(node.range)
            if let element = findAccessibilityElement(id: node.id, in: accessibilityIndexElements()) {
                NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
            } else {
                NSAccessibility.post(element: self, notification: .focusedUIElementChanged)
            }
        }
        needsDisplay = true
    }

    private func findAccessibilityElement(
        id: DocumentAccessibilityIndex.NodeID,
        in elements: [DocumentAccessibilityElement]
    ) -> DocumentAccessibilityElement? {
        for element in elements {
            if element.node.id == id { return element }
            if let children = element.accessibilityChildren() as? [DocumentAccessibilityElement],
                let found = findAccessibilityElement(id: id, in: children)
            {
                return found
            }
        }
        return nil
    }

    private func drawInteractiveFocusRing(in dirtyRect: NSRect) {
        guard focusManager.isActive,
            let node = focusManager.focusedNode(in: accessibilityIndex),
            let rect = accessibilityViewRect(for: node),
            !rect.isEmpty
        else { return }

        let scale = BlockControlLayout.clampedScale(theme.scaleFactor)
        let lineWidth = max(2.0, (2.0 * scale).rounded())
        let outset = max(3.0, (3.0 * scale).rounded())
        let cornerRadius = max(4.0, (4.0 * scale).rounded())
        let ringRect = rect.insetBy(dx: -outset, dy: -outset)
        guard dirtyRect.intersects(ringRect.insetBy(dx: -lineWidth, dy: -lineWidth)) else {
            return
        }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        let halo = NSBezierPath(
            roundedRect: ringRect.insetBy(dx: -1, dy: -1),
            xRadius: cornerRadius + 1,
            yRadius: cornerRadius + 1)
        NSColor.keyboardFocusIndicatorColor.withAlphaComponent(0.32).setStroke()
        halo.lineWidth = lineWidth + 2
        halo.stroke()

        let ring = NSBezierPath(
            roundedRect: ringRect,
            xRadius: cornerRadius,
            yRadius: cornerRadius)
        NSColor.keyboardFocusIndicatorColor.setStroke()
        ring.lineWidth = lineWidth
        ring.stroke()
    }
}
