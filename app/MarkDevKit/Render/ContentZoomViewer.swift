//
//  ContentZoomViewer.swift
//  MarkDevKit
//
//  A diagram, a picture, or a formula, opened large.
//

import AppKit

/// Renders a block at viewing size rather than at reading size.
///
/// The editor draws rendered content to fit the column it is written in, which
/// is the right size to read a note at and the wrong size to *look* at a
/// twenty-node flowchart. Zooming the bitmap the fragment already holds would
/// magnify a 600-point picture and show its pixels; this re-renders the same
/// source, so a diagram opened large is drawn large — the vectors are laid out
/// again, not resampled.
///
/// Separate from the window so the sizes are assertable without one.
@MainActor
public enum ZoomedContent {
    /// Width a diagram is laid out to when opened.
    ///
    /// Generous rather than unbounded: the rasteriser doubles this for Retina
    /// and caps the result by pixel count, so a wider figure here buys detail
    /// up to that cap and nothing beyond it.
    public static let diagramWidth: CGFloat = 2000

    /// Bitmap pixels per point a diagram is rasterised at when opened.
    ///
    /// A graph's layout size is decided by the graph, not by the column, so a
    /// small diagram is already at its natural size in the editor and asking
    /// for a wider one changes nothing about it. Detail is what a viewer adds:
    /// this is what lets a reader magnify into a node's label and still find
    /// letters there.
    public static let diagramScale: CGFloat = 4

    /// Point size a formula is typeset at when opened.
    public static let mathFontSize: CGFloat = 64

    /// The most an image is scaled *down* to. Above this it is shown as it is:
    /// the viewer's job is to show the file, not to resample it.
    public static let imageWidth: CGFloat = 8000

    /// Width a vector image is laid out at when opened.
    ///
    /// A vector has no pixels to resample — magnifying one is *rendering* it,
    /// which is the whole bargain this viewer makes — so opening it large
    /// means laying it out large, and any width the note asked for is a
    /// statement about the page rather than about the file. A raster has no
    /// such freedom and keeps its own size, which is why the two are asked
    /// for differently.
    ///
    /// Rasterised at the ordinary Retina scale rather than the diagram's
    /// fourfold: here the *size* is what the viewer adds. A diagram is already
    /// at its natural size in the editor, since a graph's layout size is the
    /// graph's own, so detail is all there is to add there.
    public static let vectorWidth: CGFloat = 2000

    /// Renders `block` at viewing size.
    public static func render(
        _ block: RenderedBlock,
        documentDirectory: URL?,
        textColor: NSColor,
        appearance: SemanticPalette.Appearance
    ) -> Result<RenderedContent, RenderFailure> {
        switch block.kind {
        case .math:
            return RichContentRenderer.shared.math(
                block.source, fontSize: mathFontSize, color: textColor, display: true)
        case .diagram:
            return RichContentRenderer.shared.diagram(
                block.source,
                maxWidth: diagramWidth,
                dark: appearance.isDark,
                highContrast: appearance.isHighContrast,
                scale: diagramScale)
        case .image(let alt):
            let scalable = RichContentRenderer.shared.isScalable(
                at: block.source, relativeTo: documentDirectory)
            return RichContentRenderer.shared.image(
                at: block.source, relativeTo: documentDirectory,
                maxWidth: scalable ? vectorWidth : imageWidth,
                width: scalable ? vectorWidth : nil
            )
            .mapError { failure in
                alt.isEmpty ? failure : RenderFailure(reason: "\(alt) — \(failure.reason)")
            }
        case .htmlComment:
            return .failure(RenderFailure(reason: "Nothing to open large"))
        case .noteEmbed(let title):
            return RichContentRenderer.shared.noteEmbed(
                block.source,
                title: title,
                relativeTo: documentDirectory,
                maxWidth: 900,
                textColor: textColor,
                dark: appearance.isDark,
                highContrast: appearance.isHighContrast)
        case .htmlFlow(let flow):
            guard flow.images.count == 1, let image = flow.images.first else {
                return .failure(RenderFailure(reason: "Nothing to open large"))
            }
            let alt = image.alt
            let scalable = RichContentRenderer.shared.isScalable(
                at: image.source, relativeTo: documentDirectory)
            return RichContentRenderer.shared.image(
                at: image.source, relativeTo: documentDirectory,
                maxWidth: scalable ? vectorWidth : imageWidth,
                width: scalable ? vectorWidth : nil
            )
            .mapError { failure in
                alt.isEmpty ? failure : RenderFailure(reason: "\(alt) — \(failure.reason)")
            }
        }
    }

    /// Renders `block` at viewing size.
    public static func render(
        _ block: RenderedBlock,
        documentDirectory: URL?,
        textColor: NSColor,
        dark: Bool,
        highContrast: Bool = false
    ) -> Result<RenderedContent, RenderFailure> {
        render(
            block,
            documentDirectory: documentDirectory,
            textColor: textColor,
            appearance: SemanticPalette.Appearance(dark: dark, highContrast: highContrast))
    }

    /// What the window is called.
    ///
    /// A picture is named by its file, since that is the name the reader knows
    /// it by; the other two have no name to use, so they are named by kind.
    public static func title(for block: RenderedBlock) -> String {
        switch block.kind {
        case .math: return "Formula"
        case .diagram: return "Diagram"
        case .image:
            let name = (block.source as NSString).lastPathComponent
            return name.isEmpty ? "Image" : name
        case .htmlComment:
            return "Comment"
        case .noteEmbed(let title):
            return title
        case .htmlFlow(let flow):
            if flow.images.count == 1, let image = flow.images.first {
                let name = (image.source as NSString).lastPathComponent
                if !name.isEmpty { return name }
                if !image.alt.isEmpty { return image.alt }
            }
            return "Image"
        }
    }

    /// VoiceOver label derived from `block`'s semantic metadata (alt text,
    /// LaTeX source summary, Mermaid diagram kind/header, or embedded note title).
    public static func accessibilityDescription(for block: RenderedBlock) -> String {
        switch block.kind {
        case .image(let alt):
            let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            let name = (block.source as NSString).lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? "Image" : "Image: \(name)"
        case .htmlFlow(let flow):
            if flow.images.count == 1, let image = flow.images.first {
                let trimmed = image.alt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
                let name = (image.source as NSString).lastPathComponent
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { return "Image: \(name)" }
            }
            return "Image"
        case .math:
            let summary = collapsedSummary(block.source, limit: 120)
            return summary.isEmpty ? "Math formula" : "Math formula: \(summary)"
        case .diagram:
            return diagramAccessibilityDescription(for: block.source)
        case .noteEmbed(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Embedded note" : "Embedded note: \(trimmed)"
        case .htmlComment:
            return "HTML comment"
        }
    }

    private static func collapsedSummary(_ source: String, limit: Int) -> String {
        let collapsed = source
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    private static func diagramAccessibilityDescription(for source: String) -> String {
        let header = source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && !$0.hasPrefix("%%") } ?? ""
        guard !header.isEmpty else { return "Diagram" }

        let lowered = header.lowercased()
        if lowered.hasPrefix("flowchart") || lowered.hasPrefix("graph") {
            return "Mermaid flowchart diagram"
        } else if lowered.hasPrefix("sequencediagram") {
            return "Mermaid sequence diagram"
        } else if lowered.hasPrefix("classdiagram") {
            return "Mermaid class diagram"
        } else if lowered.hasPrefix("statediagram") {
            return "Mermaid state diagram"
        } else if lowered.hasPrefix("erdiagram") {
            return "Mermaid entity relationship diagram"
        } else if lowered.hasPrefix("xychart") {
            return "Mermaid XY chart diagram"
        } else if lowered.hasPrefix("gantt") {
            return "Mermaid Gantt chart diagram"
        } else if lowered.hasPrefix("pie") {
            return "Mermaid pie chart diagram"
        } else if lowered.hasPrefix("mindmap") {
            return "Mermaid mindmap diagram"
        } else if lowered.hasPrefix("timeline") {
            return "Mermaid timeline diagram"
        } else if lowered.hasPrefix("gitgraph") {
            return "Mermaid Git graph diagram"
        }
        return "Diagram: \(collapsedSummary(header, limit: 60))"
    }

    /// The magnification that fits `content` into `viewport`.
    ///
    /// Never above 1: opening a small picture should show it at its own size,
    /// not blown up to fill a window it was never drawn for. Zooming past that
    /// is the reader's decision, and the scroll view already offers it.
    public static func fitMagnification(content: CGSize, viewport: CGSize) -> CGFloat {
        guard content.width > 0, content.height > 0,
            viewport.width > 0, viewport.height > 0,
            content.width.isFinite, content.height.isFinite
        else { return 1 }
        return min(1, min(viewport.width / content.width, viewport.height / content.height))
    }

    /// Structured VoiceOver label derived from `block.kind` and source/alt metadata.
    public static func accessibilityLabel(for block: RenderedBlock) -> String {
        switch block.kind {
        case .image(let alt):
            let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return "Image: \(trimmed)"
            }
            let name = (block.source as NSString).lastPathComponent
            return name.isEmpty ? "Image" : "Image: \(name)"
        case .math:
            let summary = compactSummary(block.source)
            return summary.isEmpty ? "Math equation" : "Math equation: \(summary)"
        case .diagram:
            let summary = firstMeaningfulLine(block.source)
            return summary.isEmpty ? "Mermaid diagram" : "Mermaid diagram: \(summary)"
        case .htmlFlow(let flow):
            if flow.images.count == 1, let image = flow.images.first {
                let trimmed = image.alt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return "Image: \(trimmed)"
                }
                let name = (image.source as NSString).lastPathComponent
                return name.isEmpty ? "Image" : "Image: \(name)"
            }
            return "HTML content"
        case .noteEmbed(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Embedded note" : "Embedded note: \(trimmed)"
        case .htmlComment:
            return "HTML comment"
        }
    }

    /// Full heading and text alternative/source body for screen-reader inspection.
    public static func sourceDescription(for block: RenderedBlock) -> (heading: String, body: String) {
        switch block.kind {
        case .math:
            return ("LaTeX Source", block.source)
        case .diagram:
            return ("Mermaid Diagram Source", block.source)
        case .image(let alt):
            let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return ("Image Description", "Alt text: \(trimmed)\nSource: \(block.source)")
            }
            return ("Image Source", block.source)
        case .htmlFlow(let flow):
            if flow.images.count == 1, let image = flow.images.first {
                let trimmed = image.alt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return ("Image Description", "Alt text: \(trimmed)\nSource: \(image.source)")
                }
                return ("Image Source", image.source)
            }
            return ("HTML Source", block.source)
        case .noteEmbed(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = trimmed.isEmpty ? block.source : "\(trimmed)\nSource: \(block.source)"
            return ("Embedded Note", body)
        case .htmlComment:
            return ("HTML Comment", block.source)
        }
    }

    private static func compactSummary(_ source: String, limit: Int = 160) -> String {
        let collapsed = source
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit - 1)) + "…"
    }

    private static func firstMeaningfulLine(_ source: String, limit: Int = 160) -> String {
        let firstLine = source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard firstLine.count > limit else { return firstLine }
        return String(firstLine.prefix(limit - 1)) + "…"
    }
}

/// The window rendered content opens in.
///
/// One window, reused: clicking three diagrams in a note should not leave three
/// windows behind for the reader to close. Presenting again replaces what is on
/// show, which is also what makes the control feel like a viewer rather than
/// like a document being opened.
@MainActor
public final class ContentZoomViewer {
    public static let shared = ContentZoomViewer()

    /// Whether this process can open a window at all.
    ///
    /// A Quick Look extension cannot: it is handed a view inside Finder's own
    /// preview panel, and a window ordered front from there is at best
    /// unexpected. The editor asks this before it draws the control, so a
    /// preview does not show an affordance that would do nothing — a dead
    /// button is worse than no button.
    public static let isAvailable: Bool = !Bundle.main.bundlePath.hasSuffix(".appex")

    private static let toolbarHeight: CGFloat = 42

    private var window: NSWindow?
    private var scrollView: ZoomScrollView?
    private let imageView: NSImageView = {
        let view = NSImageView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        return view
    }()
    private var toolbarTarget: ToolbarActionTarget?
    private var zoomOutButton: NSButton?
    private var zoomInButton: NSButton?
    private var fitButton: NSButton?
    private var actualSizeButton: NSButton?
    private var sourceButton: NSButton?
    private var magnificationLabel: NSTextField?
    private var sourcePopover: NSPopover?
    private var sourceHeadingField: NSTextField?
    private var sourceTextView: NSTextView?
    /// Shown in place of the picture when it cannot be rendered. A label rather
    /// than something drawn in the scroll view: the clip view fills the scroll
    /// view's bounds and paints its background over anything the scroll view
    /// draws itself, so text put there is text nobody sees.
    private let failureLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.alignment = .center
        label.font = NSFont.preferredFont(forTextStyle: .callout)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 4
        return label
    }()

    public init() {}

    /// Where a re-render reads its ink and appearance from.
    ///
    /// A closure rather than two values because the answer can change while
    /// the window is open: the system flips appearance under it, and a bitmap
    /// rendered for light stays black-on-dark after one — the same failure
    /// the editor's fragments carry generation stamps for. The provider lets
    /// ``rerenderForCurrentAppearance()`` ask again at flip time; the editor
    /// answers through its own `resolvedInk`, so there is exactly one place
    /// ink meets an appearance.
    public typealias InkProvider = () -> (textColor: NSColor, appearance: SemanticPalette.Appearance)

    /// Opens `block` at viewing size, or reports why it cannot be shown.
    @discardableResult
    public func present(
        _ block: RenderedBlock,
        documentDirectory: URL?,
        textColor: NSColor,
        appearance: SemanticPalette.Appearance
    ) -> Bool {
        present(block, documentDirectory: documentDirectory) { (textColor, appearance) }
    }

    /// Opens `block` at viewing size, or reports why it cannot be shown.
    @discardableResult
    public func present(
        _ block: RenderedBlock,
        documentDirectory: URL?,
        textColor: NSColor,
        dark: Bool,
        highContrast: Bool = false
    ) -> Bool {
        present(
            block,
            documentDirectory: documentDirectory,
            textColor: textColor,
            appearance: SemanticPalette.Appearance(dark: dark, highContrast: highContrast))
    }

    /// Opens `block` at viewing size, with ink that can be asked again when
    /// the appearance changes underneath an open window.
    @discardableResult
    public func present(
        _ block: RenderedBlock,
        documentDirectory: URL?,
        ink: @escaping InkProvider
    ) -> Bool {
        current = (block, documentDirectory, ink)
        let title = ZoomedContent.title(for: block)
        let (textColor, appearance) = ink()
        switch ZoomedContent.render(
            block, documentDirectory: documentDirectory,
            textColor: textColor, appearance: appearance)
        {
        case .success(let content):
            show(content, title: title)
            return true
        case .failure(let failure):
            // Never a blank window: the block rendered at reading size, so if
            // it cannot render at viewing size the reader is owed the reason
            // rather than an empty frame.
            show(failure: failure, title: title)
            return false
        }
    }

    /// What is on show, so an appearance change under an open window can
    /// render it again.
    private var current: (
        block: RenderedBlock, directory: URL?, ink: InkProvider
    )?

    /// Re-renders what is on show for the appearance the window now has.
    ///
    /// Called from the scroll view's appearance hook. Failure keeps the old
    /// picture on screen — a stale-but-visible diagram beats a blank window,
    /// and the reader can always close and reopen.
    private func rerenderForCurrentAppearance() {
        guard isPresented, let current else { return }
        let (textColor, appearance) = current.ink()
        switch ZoomedContent.render(
            current.block, documentDirectory: current.directory,
            textColor: textColor, appearance: appearance)
        {
        case .success(let content) where content.cgImage != nil:
            swapImage(to: content)
        default:
            break
        }
    }

    /// Swaps the bitmap without disturbing zoom or reading position.
    ///
    /// Heights are stable across an appearance change — the same typeset
    /// metrics, different ink — so magnification carries over untouched.
    private func swapImage(to content: RenderedContent) {
        let oldFrame = imageView.frame
        let magnification = scrollView?.magnification
        let offset = scrollView?.contentView.bounds.origin

        imageView.image = content.image
        imageView.frame = CGRect(origin: .zero, size: content.size)
        applyImageAccessibility(for: current?.block)

        if content.size != oldFrame.size {
            // Only where the picture itself changed size does the fit need
            // rethinking; same-size swaps keep whatever the reader had.
            scrollView?.documentView = imageView
            if let magnification { scrollView?.magnification = magnification }
        } else if let offset, let scrollView {
            scrollView.contentView.scroll(to: offset)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        contentSize = content.size
        updateMagnificationReadout(announce: false)
    }

    /// Closes the viewer, if it is open.
    public func dismiss() {
        sourcePopover?.performClose(nil)
        window?.close()
    }

    /// Whether the viewer is on screen.
    public var isPresented: Bool { window?.isVisible ?? false }

    /// The size of what is currently on show, for tests and for sizing.
    private(set) var contentSize: CGSize = .zero

    /// The bitmap on show, for tests.
    var shownImageForTesting: NSImage? { imageView.image }

    /// The appearance the viewer window currently resolves to, for tests.
    var effectiveAppearanceForTesting: NSAppearance? { scrollView?.effectiveAppearance }

    /// Testing accessors for accessibility and zoom toolbar verification.
    var imageViewForTesting: NSImageView { imageView }
    var scrollViewForTesting: ZoomScrollView? { scrollView }
    var failureLabelForTesting: NSTextField { failureLabel }
    var zoomOutButtonForTesting: NSButton? { zoomOutButton }
    var zoomInButtonForTesting: NSButton? { zoomInButton }
    var fitButtonForTesting: NSButton? { fitButton }
    var actualSizeButtonForTesting: NSButton? { actualSizeButton }
    var sourceButtonForTesting: NSButton? { sourceButton }
    var magnificationLabelForTesting: NSTextField? { magnificationLabel }
    var sourcePopoverForTesting: NSPopover? { sourcePopover }
    var sourceTextForTesting: String? { sourceTextView?.string }
    private(set) var lastAnnouncementForTesting: String?

    static func magnificationPercentage(_ magnification: CGFloat) -> Int {
        guard magnification.isFinite, magnification > 0 else { return 100 }
        return max(1, Int((magnification * 100).rounded()))
    }

    private func updateZoomAccessibilityValue(magnification: CGFloat) {
        let percent = Self.magnificationPercentage(magnification)
        imageView.setAccessibilityValue("\(percent)% zoom")
    }

    private func applyImageAccessibility(for block: RenderedBlock?) {
        imageView.setAccessibilityElement(true)
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityIdentifier("contentZoom.image")
        if let block {
            imageView.setAccessibilityLabel(ZoomedContent.accessibilityLabel(for: block))
        } else {
            imageView.setAccessibilityLabel("Zoomed content")
        }
        imageView.setAccessibilityHelp(
            "Use the zoom controls below or press +, -, 0, or 1 to adjust magnification.")
        updateZoomAccessibilityValue(magnification: scrollView?.magnification ?? 1)
    }

    private func show(_ content: RenderedContent, title: String) {
        let host = prepareWindow(titled: title)
        sourcePopover?.performClose(nil)
        contentSize = content.size

        imageView.image = content.image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.frame = CGRect(origin: .zero, size: content.size)
        applyImageAccessibility(for: current?.block)
        scrollView?.documentView = imageView
        setZoomControlsEnabled(true)
        updateSourcePopoverContent()

        host.setContentSize(Self.windowSize(for: content.size, on: host.screen))
        host.contentView?.layoutSubtreeIfNeeded()
        host.center()
        fitToWindow(announce: false)
        present(host)
    }

    private func show(failure: RenderFailure, title: String) {
        let host = prepareWindow(titled: title)
        sourcePopover?.performClose(nil)
        contentSize = .zero
        failureLabel.stringValue = failure.reason
        failureLabel.frame = CGRect(x: 0, y: 0, width: 380, height: 120)
        scrollView?.magnification = 1
        scrollView?.documentView = failureLabel
        setZoomControlsEnabled(false)
        updateSourcePopoverContent()
        updateMagnificationReadout(announce: false)
        host.setContentSize(CGSize(width: 420, height: 160 + Self.toolbarHeight))
        host.contentView?.layoutSubtreeIfNeeded()
        host.center()
        present(host)
    }

    private func present(_ host: NSWindow) {
        host.makeKeyAndOrderFront(nil)
        if let scrollView { host.makeFirstResponder(scrollView) }
        NSApp?.activate()
    }

    private func setZoomControlsEnabled(_ enabled: Bool) {
        zoomOutButton?.isEnabled = enabled
        zoomInButton?.isEnabled = enabled
        fitButton?.isEnabled = enabled
        actualSizeButton?.isEnabled = enabled
        sourceButton?.isEnabled = current != nil
    }

    /// Scales the content to fit the window, as it is first shown.
    private func fitToWindow(announce: Bool = true) {
        guard let scrollView, scrollView.documentView != nil else { return }
        let magnification = ZoomedContent.fitMagnification(
            content: contentSize, viewport: scrollView.contentSize)
        scrollView.magnification = magnification
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateMagnificationReadout(announce: announce)
    }

    private func updateMagnificationReadout(announce: Bool) {
        let magnification = scrollView?.magnification ?? 1
        let percentage = Self.magnificationPercentage(magnification)
        let text = "\(percentage)%"
        magnificationLabel?.stringValue = text
        magnificationLabel?.setAccessibilityValue(text)
        updateZoomAccessibilityValue(magnification: magnification)
        if announce {
            let announcement = "Zoom \(text)"
            scrollView?.onAnnouncement?(announcement)
            postAccessibilityAnnouncement(announcement)
        }
    }

    private func postAccessibilityAnnouncement(_ message: String) {
        lastAnnouncementForTesting = message
        guard let host = window else { return }
        NSAccessibility.post(
            element: host,
            notification: .announcementRequested,
            userInfo: [
                NSAccessibility.NotificationUserInfoKey.announcement: message,
                NSAccessibility.NotificationUserInfoKey.priority:
                    NSAccessibilityPriorityLevel.medium.rawValue,
            ])
    }

    private func updateSourcePopoverContent() {
        guard let block = current?.block else { return }
        let description = ZoomedContent.sourceDescription(for: block)
        sourceHeadingField?.stringValue = description.heading
        sourceTextView?.string = description.body
        sourceTextView?.setAccessibilityLabel(description.heading)
    }

    func toggleSourcePopover() {
        guard let sourceButton, current != nil else { return }
        if let popover = sourcePopover, popover.isShown {
            popover.performClose(sourceButton)
            return
        }
        let popover = prepareSourcePopover()
        updateSourcePopoverContent()
        popover.show(relativeTo: sourceButton.bounds, of: sourceButton, preferredEdge: .maxY)
        if let sourceTextView {
            popover.contentViewController?.view.window?.makeFirstResponder(sourceTextView)
        }
    }

    private func prepareSourcePopover() -> NSPopover {
        if let sourcePopover { return sourcePopover }

        let controller = NSViewController()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 220))
        root.wantsLayer = true

        let heading = NSTextField(labelWithString: "Source")
        heading.font = NSFont.preferredFont(forTextStyle: .headline)
        heading.textColor = .labelColor
        heading.translatesAutoresizingMaskIntoConstraints = false
        heading.setAccessibilityIdentifier("contentZoom.sourceHeading")

        let textScroll = NSScrollView()
        textScroll.hasVerticalScroller = true
        textScroll.borderType = .bezelBorder
        textScroll.drawsBackground = true
        textScroll.backgroundColor = .textBackgroundColor
        textScroll.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 356, height: 170))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textColor = .labelColor
        let bodySize = NSFont.preferredFont(forTextStyle: .callout).pointSize
        textView.font = NSFont.monospacedSystemFont(ofSize: bodySize, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityIdentifier("contentZoom.sourceText")
        textScroll.documentView = textView

        root.addSubview(heading)
        root.addSubview(textScroll)
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            heading.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            textScroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            textScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            textScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            textScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])

        controller.view = root

        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 380, height: 220)

        sourceHeadingField = heading
        sourceTextView = textView
        sourcePopover = popover
        return popover
    }

    private func makeToolbarButton(
        title: String,
        accessibilityLabel: String,
        accessibilityHelp: String,
        identifier: String,
        toolTip: String,
        target: ToolbarActionTarget,
        action: Selector
    ) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.font = NSFont.preferredFont(forTextStyle: .callout)
        button.toolTip = toolTip
        button.setAccessibilityLabel(accessibilityLabel)
        button.setAccessibilityHelp(accessibilityHelp)
        button.setAccessibilityIdentifier(identifier)
        return button
    }

    /// The window, built on first use and reused after that.
    private func prepareWindow(titled title: String) -> NSWindow {
        if let window {
            window.title = title
            return window
        }

        let initialRect = CGRect(x: 0, y: 0, width: 640, height: 480)
        let container = NSView(frame: initialRect)

        let scroll = ZoomScrollView(frame: initialRect)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        // The scroll view owns zooming: pinch, smart-magnify, and the
        // magnification bounds are all AppKit's, and a hand-rolled transform
        // beside them would be a second answer to the same question.
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.05
        scroll.maxMagnification = 12

        // A filled box rather than `.separator`: that one reads its direction
        // from its frame, and an empty frame makes it a vertical rule whose
        // one-point width the constraints below would give to the window.
        let divider = NSBox()
        divider.boxType = .custom
        divider.borderWidth = 0
        divider.fillColor = .separatorColor
        divider.translatesAutoresizingMaskIntoConstraints = false

        let toolbarBackground = NSBox()
        toolbarBackground.boxType = .custom
        toolbarBackground.borderType = .noBorder
        toolbarBackground.borderWidth = 0
        toolbarBackground.contentViewMargins = .zero
        toolbarBackground.fillColor = .windowBackgroundColor
        toolbarBackground.translatesAutoresizingMaskIntoConstraints = false

        let target = ToolbarActionTarget(
            onZoomOut: { [weak self] in self?.scrollView?.zoomOut() },
            onZoomIn: { [weak self] in self?.scrollView?.zoomIn() },
            onFit: { [weak self] in self?.fitToWindow(announce: true) },
            onActualSize: { [weak self] in self?.scrollView?.resetToActualSize() },
            onToggleSource: { [weak self] in self?.toggleSourcePopover() }
        )

        let zoomOut = makeToolbarButton(
            title: "Zoom Out",
            accessibilityLabel: "Zoom Out",
            accessibilityHelp: "Decrease magnification (-)",
            identifier: "contentZoom.zoomOut",
            toolTip: "Zoom Out (-)",
            target: target,
            action: #selector(ToolbarActionTarget.zoomOutPressed))

        let readout = NSTextField(labelWithString: "100%")
        let calloutSize = NSFont.preferredFont(forTextStyle: .callout).pointSize
        readout.font = NSFont.monospacedDigitSystemFont(ofSize: calloutSize, weight: .medium)
        readout.textColor = .labelColor
        readout.alignment = .center
        readout.setAccessibilityLabel("Zoom Level")
        readout.setAccessibilityValue("100%")
        readout.setAccessibilityIdentifier("contentZoom.magnification")
        readout.widthAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true

        let zoomIn = makeToolbarButton(
            title: "Zoom In",
            accessibilityLabel: "Zoom In",
            accessibilityHelp: "Increase magnification (+)",
            identifier: "contentZoom.zoomIn",
            toolTip: "Zoom In (+)",
            target: target,
            action: #selector(ToolbarActionTarget.zoomInPressed))

        let fit = makeToolbarButton(
            title: "Fit",
            accessibilityLabel: "Fit to Window",
            accessibilityHelp: "Fit content to window (0)",
            identifier: "contentZoom.fit",
            toolTip: "Fit to Window (0)",
            target: target,
            action: #selector(ToolbarActionTarget.fitPressed))

        let actualSize = makeToolbarButton(
            title: "100%",
            accessibilityLabel: "Actual Size",
            accessibilityHelp: "Reset magnification to 100% (1)",
            identifier: "contentZoom.actualSize",
            toolTip: "Actual Size (1)",
            target: target,
            action: #selector(ToolbarActionTarget.actualSizePressed))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let source = makeToolbarButton(
            title: "Source",
            accessibilityLabel: "Source Description",
            accessibilityHelp: "Inspect full alt text, LaTeX, or Mermaid source",
            identifier: "contentZoom.source",
            toolTip: "Show Source Description",
            target: target,
            action: #selector(ToolbarActionTarget.sourcePressed))

        let stack = NSStackView(views: [zoomOut, readout, zoomIn, fit, actualSize, spacer, source])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(scroll)
        container.addSubview(divider)
        container.addSubview(toolbarBackground)
        // Beside the bar's background and pinned to it, not its content view:
        // a box does not pass its content's size on, so the window could be
        // narrower than the buttons it has to show.
        container.addSubview(stack)

        // The bar is as tall as its buttons need and no taller; without this
        // it and the scroll view share the window however layout likes.
        let toolbarHeight = toolbarBackground.heightAnchor.constraint(
            equalToConstant: Self.toolbarHeight)
        toolbarHeight.priority = .defaultHigh

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),

            divider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: toolbarBackground.topAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            toolbarBackground.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            toolbarBackground.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            toolbarBackground.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            toolbarBackground.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.toolbarHeight),
            toolbarHeight,

            stack.topAnchor.constraint(equalTo: toolbarBackground.topAnchor),
            stack.leadingAnchor.constraint(equalTo: toolbarBackground.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: toolbarBackground.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: toolbarBackground.bottomAnchor),
        ])

        scroll.nextKeyView = zoomOut
        zoomOut.nextKeyView = zoomIn
        zoomIn.nextKeyView = fit
        fit.nextKeyView = actualSize
        actualSize.nextKeyView = source
        source.nextKeyView = scroll

        let host = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        host.title = title
        // The window outlives being closed, because the viewer is reused;
        // without this AppKit deallocates it on close and the next present
        // resurrects a freed window.
        host.isReleasedWhenClosed = false
        host.contentView = container
        // Without one, AppKit works out its own key view loop the first time
        // the window is ordered in and discards the order wired above.
        host.initialFirstResponder = scroll
        host.tabbingMode = .disallowed

        scroll.onClose = { [weak host] in host?.close() }
        scroll.onFit = { [weak self] in self?.fitToWindow(announce: true) }
        scroll.onMagnificationChange = { [weak self] _ in
            self?.updateMagnificationReadout(announce: true)
        }
        scroll.onAppearanceChange = { [weak self] in
            self?.rerenderForCurrentAppearance()
        }

        window = host
        scrollView = scroll
        toolbarTarget = target
        zoomOutButton = zoomOut
        zoomInButton = zoomIn
        fitButton = fit
        actualSizeButton = actualSize
        sourceButton = source
        magnificationLabel = readout
        return host
    }

    /// A window big enough to show `content` without covering the screen.
    static func windowSize(for content: CGSize, on screen: NSScreen?) -> CGSize {
        let visible = (screen ?? NSScreen.main)?.visibleFrame.size
            ?? CGSize(width: 1440, height: 900)
        let width = min(max(content.width + 40, 460), visible.width * 0.85)
        let height = min(max(content.height + 40 + toolbarHeight, 260 + toolbarHeight), visible.height * 0.85)
        return CGSize(width: width.rounded(), height: height.rounded())
    }
}

@MainActor
private final class ToolbarActionTarget: NSObject {
    private let onZoomOut: () -> Void
    private let onZoomIn: () -> Void
    private let onFit: () -> Void
    private let onActualSize: () -> Void
    private let onToggleSource: () -> Void

    init(
        onZoomOut: @escaping () -> Void,
        onZoomIn: @escaping () -> Void,
        onFit: @escaping () -> Void,
        onActualSize: @escaping () -> Void,
        onToggleSource: @escaping () -> Void
    ) {
        self.onZoomOut = onZoomOut
        self.onZoomIn = onZoomIn
        self.onFit = onFit
        self.onActualSize = onActualSize
        self.onToggleSource = onToggleSource
    }

    @objc func zoomOutPressed() { onZoomOut() }
    @objc func zoomInPressed() { onZoomIn() }
    @objc func fitPressed() { onFit() }
    @objc func actualSizePressed() { onActualSize() }
    @objc func sourcePressed() { onToggleSource() }
}

/// The scroll view the zoomed content sits in.
///
/// Subclassed for two things AppKit will not do on its own: the keyboard, since
/// a window with no text field and no menu of its own receives nothing, and the
/// explanation drawn when there is no picture to show.
final class ZoomScrollView: NSScrollView {
    var onClose: (() -> Void)?
    var onFit: (() -> Void)?
    /// Fired whenever magnification updates so toolbar readout and zoomed image
    /// accessibility value stay synchronized.
    var onMagnificationChange: ((CGFloat) -> Void)?
    /// Fired when the appearance this window resolves to has changed, so the
    /// bitmap on show can be rendered again for it.
    var onAppearanceChange: (() -> Void)?
    /// Optional observer invoked when a VoiceOver magnification announcement
    /// is posted, allowing tests to assert spoken feedback directly.
    var onAnnouncement: ((String) -> Void)?

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    /// `NSScrollView` offers the keyboard to its document and reports failure
    /// when the document declines it, as a picture does. The window would then
    /// keep the keyboard, and `+`, `-`, `0`, `1` and Escape would do nothing.
    override func becomeFirstResponder() -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [
            NSAccessibilityCustomAction(name: "Zoom In") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    self.zoomIn()
                    return true
                }
            },
            NSAccessibilityCustomAction(name: "Zoom Out") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    self.zoomOut()
                    return true
                }
            },
            NSAccessibilityCustomAction(name: "Fit to Window") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    self.onFit?()
                    return true
                }
            },
            NSAccessibilityCustomAction(name: "Actual Size") { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    self.resetToActualSize()
                    return true
                }
            },
        ]
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        onMagnificationChange?(magnification)
    }

    override func keyDown(with event: NSEvent) {
        guard handleKeyCharacters(event.charactersIgnoringModifiers) else {
            super.keyDown(with: event)
            return
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        if event.charactersIgnoringModifiers == "w" {
            onClose?()
            return true
        }
        return handleKeyCharacters(event.charactersIgnoringModifiers)
    }

    func zoomIn() {
        zoom(to: magnification * 1.25)
    }

    func zoomOut() {
        zoom(to: magnification * 0.8)
    }

    func resetToActualSize() {
        zoom(to: 1)
    }

    /// The viewer's whole keyboard, in one place.
    ///
    /// Accepted with and without ⌘: there is nothing here to type into, so a
    /// bare `+` can only mean zoom.
    @discardableResult
    func handleKeyCharacters(_ characters: String?) -> Bool {
        switch characters {
        case "\u{1b}":
            onClose?()
        case "0":
            onFit?()
        case "1":
            resetToActualSize()
        case "+", "=":
            zoomIn()
        case "-", "_":
            zoomOut()
        default:
            return false
        }
        return true
    }

    private func zoom(to magnification: CGFloat) {
        let clamped = min(max(magnification, minMagnification), maxMagnification)
        let centre = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        setMagnification(clamped, centeredAt: centre)
        onMagnificationChange?(self.magnification)
    }
}
