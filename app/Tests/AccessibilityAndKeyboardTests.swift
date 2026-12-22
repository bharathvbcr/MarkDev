//
//  AccessibilityAndKeyboardTests.swift
//  MarkDevKitTests
//
//  Tests for MarkdownTextView accessibility tree proxies, caret-based keyboard
//  commands, GraphView keyboard navigation, and zoom scaling of drawn chrome.
//

import AppKit
import CoreText
import XCTest

@testable import MarkDevKit

@MainActor
final class AccessibilityAndKeyboardTests: XCTestCase {

    // MARK: - Helpers

    private func makeView(
        _ markdown: String,
        mode: EditorMode = .livePreview,
        zoomFactor: CGFloat = 1.0,
        inWindow: Bool = false
    ) -> (view: MarkdownTextView, window: NSWindow?) {
        let view = MarkdownTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 800)
        view.mode = mode
        if zoomFactor != 1.0 {
            view.zoomFactor = zoomFactor
        }
        view.setMarkdown(markdown)
        var hostedWindow: NSWindow?
        if inWindow {
            let window = NSWindow(
                contentRect: NSRect(x: 100, y: 100, width: 640, height: 800),
                styleMask: [.titled],
                backing: .buffered,
                defer: false)
            window.contentView = view
            window.layoutIfNeeded()
            hostedWindow = window
        }
        ensureLayout(view)
        return (view, hostedWindow)
    }

    private func ensureLayout(_ view: MarkdownTextView) {
        if let manager = view.textLayoutManager {
            manager.ensureLayout(for: manager.documentRange)
        }
    }

    private func accessibilityProxies(in view: MarkdownTextView) -> [NSAccessibilityElement] {
        (view.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
    }

    /// Every element in the tree, depth first. Block controls (Copy, Zoom,
    /// Show source) are children of their block's element in the shared
    /// accessibility index, not siblings of it.
    private func allAccessibilityElements(in view: MarkdownTextView) -> [NSAccessibilityElement] {
        var result: [NSAccessibilityElement] = []
        func walk(_ elements: [NSAccessibilityElement]) {
            for element in elements {
                result.append(element)
                walk((element.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement })
            }
        }
        walk(accessibilityProxies(in: view))
        return result
    }

    private func fragments(in view: MarkdownTextView) -> [MarkdownLayoutFragment] {
        guard let manager = view.textLayoutManager else { return [] }
        var result: [MarkdownLayoutFragment] = []
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: []) {
            fragment in
            if let md = fragment as? MarkdownLayoutFragment {
                result.append(md)
            }
            return true
        }
        return result
    }

    // MARK: - Accessibility tree: Task checkboxes

    func testTaskCheckboxesExposedInDocumentOrderAndToggleViaAccessibilityPress() throws {
        let markdown = """
            # Tasks

            - [ ] First task
            - [x] Second task
            """
        let (view, window) = makeView(markdown, mode: .livePreview, inWindow: true)
        _ = window
        // Place caret on the heading so neither task line reveals raw syntax.
        view.setSelectedRange(NSRange(location: 0, length: 0))
        ensureLayout(view)

        let checkboxes = accessibilityProxies(in: view).filter {
            $0.accessibilityRole() == .checkBox
        }
        try requireCount(checkboxes, 2)

        let first = checkboxes[0]
        let second = checkboxes[1]
        XCTAssertTrue(first.accessibilityLabel()?.contains("First task") == true)
        XCTAssertTrue(second.accessibilityLabel()?.contains("Second task") == true)
        XCTAssertEqual(first.accessibilityValue() as? NSNumber, 0)
        XCTAssertEqual(second.accessibilityValue() as? NSNumber, 1)

        // Screen rects must be non-empty when hosted in an NSWindow.
        XCTAssertGreaterThan(first.accessibilityFrame().width, 0)
        XCTAssertGreaterThan(first.accessibilityFrame().height, 0)
        // Document order: in Cocoa screen coordinates (origin bottom-left),
        // the first task is above the second task.
        XCTAssertGreaterThan(first.accessibilityFrame().midY, second.accessibilityFrame().midY)

        // Pressing the first checkbox via VoiceOver toggles [ ] -> [x].
        XCTAssertTrue(first.accessibilityPerformPress())
        XCTAssertEqual(first.accessibilityValue() as? NSNumber, 1)
        XCTAssertTrue(view.string.contains("- [x] First task"))

        // Pressing again toggles back to [ ].
        XCTAssertTrue(first.accessibilityPerformPress())
        XCTAssertEqual(first.accessibilityValue() as? NSNumber, 0)
        XCTAssertTrue(view.string.contains("- [ ] First task"))
    }

    // MARK: - Accessibility tree: Code block copy chip

    func testCodeBlockCopyChipExposedAndCopiesViaAccessibilityPress() throws {
        let markdown = """
            Intro paragraph.

            ```swift
            let answer = 42
            ```
            """
        let (view, _) = makeView(markdown, mode: .livePreview)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        ensureLayout(view)

        let buttons = allAccessibilityElements(in: view).filter {
            $0.accessibilityRole() == .button
        }
        let copyButton = try XCTUnwrap(
            buttons.first { $0.accessibilityLabel()?.localizedCaseInsensitiveContains("copy") == true },
            "code block should expose a Copy accessibility button")

        NSPasteboard.general.clearContents()
        XCTAssertTrue(copyButton.accessibilityPerformPress())
        let copied = NSPasteboard.general.string(forType: .string)
        XCTAssertEqual(copied?.trimmingCharacters(in: .whitespacesAndNewlines), "let answer = 42")
    }

    // MARK: - Accessibility tree: Math, Mermaid, and failed source toggle

    func testMathAndMermaidBlocksExposeImageRoleAndLabels() throws {
        let markdown = """
            Intro.

            $$
            E = mc^2
            $$

            ```mermaid
            graph TD
                A --> B
            ```
            """
        let (view, _) = makeView(markdown, mode: .reading)
        ensureLayout(view)

        let images = accessibilityProxies(in: view).filter {
            $0.accessibilityRole() == .image
        }
        XCTAssertGreaterThanOrEqual(images.count, 2)
        let labels = images.compactMap { $0.accessibilityLabel() }
        XCTAssertTrue(labels.contains { $0.contains("E = mc^2") }, "math label missing: \(labels)")
        XCTAssertTrue(labels.contains { $0.contains("A --> B") }, "diagram label missing: \(labels)")
    }

    func testFailedRenderedBlockExposesSourceToggleButton() async throws {
        let markdown = """
            Intro.

            ```mermaid
            this is not valid mermaid syntax !!!
            ```
            """
        let (view, _) = makeView(markdown, mode: .livePreview)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        ensureLayout(view)
        // Read once before the diagram has been drawn, as VoiceOver may: the
        // failure that lands afterwards has to reach the same tree.
        XCTAssertFalse(
            allAccessibilityElements(in: view).contains {
                $0.accessibilityLabel() == "Show source"
            }, "a diagram still being drawn has not failed")
        await view.settleRasters()

        let buttons = allAccessibilityElements(in: view).filter {
            $0.accessibilityRole() == .button
        }
        XCTAssertFalse(
            buttons.contains { $0.accessibilityLabel()?.hasPrefix("Zoom") == true },
            "a failure banner has no picture to zoom, and draws no Zoom chip")
        let toggle = try XCTUnwrap(
            buttons.first { $0.accessibilityLabel() == "Show source" },
            "failed diagram should expose a 'Show source' accessibility button")

        XCTAssertTrue(toggle.accessibilityPerformPress())
        ensureLayout(view)

        let updatedButtons = allAccessibilityElements(in: view).filter {
            $0.accessibilityRole() == .button
        }
        XCTAssertTrue(
            updatedButtons.contains { $0.accessibilityLabel() == "Hide source" },
            "pressing Show source should switch the chip to Hide source")
        XCTAssertEqual(
            toggle.accessibilityLabel(), "Hide source",
            "the element VoiceOver is still focused on must name what it does now")

        XCTAssertTrue(toggle.accessibilityPerformPress())
        await view.settleRasters()
        XCTAssertTrue(
            allAccessibilityElements(in: view).contains {
                $0.accessibilityLabel() == "Show source"
            }, "hiding the source brings the banner and its button back")
    }

    func testFailedFormulaExposesSourceToggleAndDrawnBlocksExposeZoom() async throws {
        let markdown = """
            Intro.

            $$
            \\notarealcommand{x}
            $$

            $$
            E = mc^2
            $$

            ```mermaid
            graph TD
                A --> B
            ```
            """
        let (view, _) = makeView(markdown, mode: .reading)
        await view.settleRasters()

        let controls = allAccessibilityElements(in: view)
            .filter { $0.accessibilityRole() == .button }
            .compactMap { $0.accessibilityLabel() }
        XCTAssertEqual(
            controls, ["Show source", "Zoom math formula", "Zoom Mermaid diagram"],
            "each block offers the one chip it draws")
    }

    // MARK: - Accessibility tree: HTML table hierarchy

    func testHTMLTableExposesTableRowCellHierarchy() throws {
        let markdown = """
            Intro.

            <table>
              <tr><td>Alpha</td><td>Beta</td></tr>
              <tr><td>Gamma</td><td>Delta</td></tr>
            </table>
            """
        let (view, _) = makeView(markdown, mode: .reading)
        ensureLayout(view)

        let table = try XCTUnwrap(
            accessibilityProxies(in: view).first { $0.accessibilityRole() == .table },
            "HTML table should expose a .table accessibility element")
        let rows = (table.accessibilityRows() ?? []).compactMap { $0 as? NSAccessibilityElement }
        try requireCount(rows, 2)
        XCTAssertTrue(rows.allSatisfy { $0.accessibilityRole() == .row })

        let firstRowCells = (rows[0].accessibilityChildren() ?? []).compactMap {
            $0 as? NSAccessibilityElement
        }
        try requireCount(firstRowCells, 2)
        XCTAssertTrue(firstRowCells.allSatisfy { $0.accessibilityRole() == .cell })
        XCTAssertEqual(firstRowCells[0].accessibilityLabel(), "Alpha")
        XCTAssertEqual(firstRowCells[1].accessibilityLabel(), "Beta")
    }

    // MARK: - Keyboard commands

    func testToggleTaskAtCaret() {
        let markdown = """
            Plain line
            - [ ] Todo item
            """
        let (view, _) = makeView(markdown, mode: .livePreview)

        // Caret on plain line does nothing.
        view.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertFalse(view.toggleTaskAtCaret())

        // Caret on task line toggles [ ] -> [x] -> [ ].
        let taskLocation = (markdown as NSString).range(of: "Todo").location
        view.setSelectedRange(NSRange(location: taskLocation, length: 0))
        XCTAssertTrue(view.toggleTaskAtCaret())
        XCTAssertTrue(view.string.contains("- [x] Todo item"))

        XCTAssertTrue(view.toggleTaskAtCaret())
        XCTAssertTrue(view.string.contains("- [ ] Todo item"))
    }

    func testToggleCalloutFoldAtCaret() {
        let markdown = """
            Plain line

            > [!note]+ Collapsible
            > Hidden body line
            """
        let (view, _) = makeView(markdown, mode: .livePreview)

        // Caret on plain line returns false.
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(view.toggleCalloutFoldAtCaret())

        // Caret inside foldable callout toggles fold state.
        let titleLocation = (markdown as NSString).range(of: "Collapsible").location
        view.setSelectedRange(NSRange(location: titleLocation, length: 0))
        XCTAssertTrue(view.toggleCalloutFoldAtCaret())
        XCTAssertTrue(view.toggleCalloutFoldAtCaret())
    }

    func testCopyActiveCodeBlockAtCaret() {
        let markdown = """
            Outside paragraph.

            ```python
            print("hello")
            ```
            """
        let (view, _) = makeView(markdown, mode: .livePreview)

        // Outside code block returns false.
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(view.copyActiveCodeBlock())

        // Inside code block copies code to pasteboard.
        NSPasteboard.general.clearContents()
        let codeLocation = (markdown as NSString).range(of: "print").location
        view.setSelectedRange(NSRange(location: codeLocation, length: 0))
        XCTAssertTrue(view.copyActiveCodeBlock())
        let copied = NSPasteboard.general.string(forType: .string)
        XCTAssertEqual(copied?.trimmingCharacters(in: .whitespacesAndNewlines), "print(\"hello\")")
    }

    func testToggleFailedBlockSourceAtCaret() async {
        let markdown = """
            Intro.

            ```mermaid
            not valid mermaid @@@
            ```
            """
        let (view, _) = makeView(markdown, mode: .livePreview)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        ensureLayout(view)

        // Outside failed block returns false.
        XCTAssertFalse(view.toggleFailedBlockSourceAtCaret())

        // Inside failed block toggles source visibility.
        let diagramLocation = (markdown as NSString).range(of: "not valid").location
        view.setSelectedRange(NSRange(location: diagramLocation, length: 0))
        ensureLayout(view)
        // Switch back to reading so the failure banner is active while caret is inside.
        view.mode = .reading
        await view.settleRasters()
        XCTAssertTrue(view.toggleFailedBlockSourceAtCaret())
        XCTAssertTrue(view.toggleFailedBlockSourceAtCaret())
    }

    func testZoomActiveRenderedBlockReturnsFalseOutsideRenderedBlock() {
        let markdown = "Just a plain paragraph."
        let (view, _) = makeView(markdown, mode: .livePreview)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(view.zoomActiveRenderedBlock())
    }

    func testCommandAvailabilityForNewEditorActions() {
        let editable = CommandAvailability(
            hasFocusedPane: true,
            paneCount: 1,
            hasDocument: true,
            hasEditorSurface: true,
            isEditorEditable: true,
            hasAttachedWritingSurface: true,
            hasTextSelection: false,
            hasProofreadingMarks: false,
            canRevealHarnessTerminal: false,
            isPerformingDestructiveOperation: false)
        XCTAssertTrue(editable.allows(.toggleTask))
        XCTAssertTrue(editable.allows(.toggleCalloutFold))
        XCTAssertTrue(editable.allows(.copyCodeBlock))
        XCTAssertTrue(editable.allows(.zoomRenderedBlock))
        XCTAssertTrue(editable.allows(.toggleFailedBlockSource))

        let reading = CommandAvailability(
            hasFocusedPane: true,
            paneCount: 1,
            hasDocument: true,
            hasEditorSurface: true,
            isEditorEditable: false,
            hasAttachedWritingSurface: true,
            hasTextSelection: false,
            hasProofreadingMarks: false,
            canRevealHarnessTerminal: false,
            isPerformingDestructiveOperation: false)
        XCTAssertFalse(reading.allows(.toggleTask), "toggling a task mutates the document")
        XCTAssertTrue(reading.allows(.toggleCalloutFold))
        XCTAssertTrue(reading.allows(.copyCodeBlock))
        XCTAssertTrue(reading.allows(.zoomRenderedBlock))
        XCTAssertTrue(reading.allows(.toggleFailedBlockSource))

        let empty = CommandAvailability(
            hasFocusedPane: true,
            paneCount: 1,
            hasDocument: false,
            hasEditorSurface: false,
            isEditorEditable: false,
            hasAttachedWritingSurface: false,
            hasTextSelection: false,
            hasProofreadingMarks: false,
            canRevealHarnessTerminal: false,
            isPerformingDestructiveOperation: false)
        XCTAssertFalse(empty.allows(.toggleTask))
        XCTAssertFalse(empty.allows(.toggleCalloutFold))
        XCTAssertFalse(empty.allows(.copyCodeBlock))
        XCTAssertFalse(empty.allows(.zoomRenderedBlock))
        XCTAssertFalse(empty.allows(.toggleFailedBlockSource))
    }

    // MARK: - GraphView keyboard navigation

    func testGraphKeyboardNavigationCyclesWrapsAndActivates() {
        let graph = VaultGraph(
            nodes: [
                VaultGraphNode(path: "a.md", title: "A", tags: [], degree: 2, depth: 0, x: 0, y: 0),
                VaultGraphNode(path: "b.md", title: "B", tags: [], degree: 1, depth: 1, x: 1, y: 0),
                VaultGraphNode(path: "c.md", title: "C", tags: [], degree: 1, depth: 1, x: 0, y: 1),
            ],
            edges: [],
            totalNotes: 3,
            truncated: false)

        // Initial selection prefers `current` if present, else first node.
        XCTAssertEqual(GraphKeyboardNavigation.initialSelection(in: graph, current: "b.md"), "b.md")
        XCTAssertEqual(GraphKeyboardNavigation.initialSelection(in: graph, current: nil), "a.md")
        XCTAssertEqual(GraphKeyboardNavigation.initialSelection(in: graph, current: "missing.md"), "a.md")

        // Next cycles forward and wraps.
        XCTAssertEqual(GraphKeyboardNavigator.step(in: graph.nodes, current: nil, delta: 1), "a.md")
        XCTAssertEqual(GraphKeyboardNavigator.step(in: graph.nodes, current: "a.md", delta: 1), "b.md")
        XCTAssertEqual(GraphKeyboardNavigator.step(in: graph.nodes, current: "c.md", delta: 1), "a.md")

        // Previous cycles backward and wraps.
        XCTAssertEqual(GraphKeyboardNavigator.step(in: graph.nodes, current: nil, delta: -1), "c.md")
        XCTAssertEqual(GraphKeyboardNavigator.step(in: graph.nodes, current: "a.md", delta: -1), "c.md")
        XCTAssertEqual(GraphKeyboardNavigator.step(in: graph.nodes, current: "b.md", delta: -1), "a.md")

        // Activation prefers selected, falls back to current.
        XCTAssertEqual(
            GraphKeyboardNavigation.activationTarget(selected: "c.md", current: "a.md", in: graph),
            "c.md")
        XCTAssertEqual(
            GraphKeyboardNavigation.activationTarget(selected: nil, current: "b.md", in: graph),
            "b.md")
        XCTAssertNil(
            GraphKeyboardNavigation.activationTarget(selected: nil, current: nil, in: graph))

        // Empty graph returns nil everywhere.
        XCTAssertNil(GraphKeyboardNavigation.initialSelection(in: .empty, current: "a.md"))
        XCTAssertNil(GraphKeyboardNavigator.step(in: VaultGraph.empty.nodes, current: "a.md", delta: 1))
        XCTAssertNil(GraphKeyboardNavigator.step(in: VaultGraph.empty.nodes, current: "a.md", delta: -1))
        XCTAssertNil(GraphKeyboardNavigation.activationTarget(selected: "a.md", current: nil, in: .empty))
    }

    // MARK: - Zoom scaling (WCAG 2.2 SC 1.4.4)

    func testBlockDecorationPaletteAndMetricsScaleAt200PercentZoom() {
        let base = BlockDecorationPalette(theme: EditorTheme.standard.scaled(by: 1.0))
        let zoomed = BlockDecorationPalette(theme: EditorTheme.standard.scaled(by: 2.0))

        XCTAssertEqual(CTFontGetSize(zoomed.labelFont), CTFontGetSize(base.labelFont) * 2.0, accuracy: 0.5)
        XCTAssertEqual(CTFontGetSize(zoomed.failureFont), CTFontGetSize(base.failureFont) * 2.0, accuracy: 0.5)

        XCTAssertEqual(
            MarkdownLayoutFragment.Metrics.checkboxSide(scale: 2.0),
            MarkdownLayoutFragment.Metrics.checkboxSide * 2.0,
            accuracy: 0.5)
        XCTAssertEqual(
            MarkdownLayoutFragment.Metrics.checkboxGutter(scale: 2.0),
            MarkdownLayoutFragment.Metrics.checkboxGutter * 2.0,
            accuracy: 0.5)
        XCTAssertEqual(
            MarkdownLayoutFragment.Metrics.labelHeight(scale: 2.0),
            MarkdownLayoutFragment.Metrics.labelHeight * 2.0,
            accuracy: 0.5)

        let panel = CGRect(x: 0, y: 0, width: 500, height: 120)
        let strip1 = MarkdownLayoutFragment.Metrics.labelHeight(scale: 1.0)
            + MarkdownLayoutFragment.Metrics.blockPadding
        let strip2 = MarkdownLayoutFragment.Metrics.labelHeight(scale: 2.0)
            + MarkdownLayoutFragment.Metrics.blockPadding

        let copy1 = BlockControlLayout.copyRect(inPanel: panel, stripHeight: strip1, scale: 1.0)
        let copy2 = BlockControlLayout.copyRect(inPanel: panel, stripHeight: strip2, scale: 2.0)
        XCTAssertEqual(copy2.width, copy1.width * 2.0, accuracy: 0.5)
        XCTAssertEqual(copy2.height, copy1.height * 2.0, accuracy: 0.5)

        let toggle2 = BlockControlLayout.sourceToggleRect(
            inCodePanel: panel,
            stripHeight: strip2,
            width: 120,
            hasCopyChip: true,
            scale: 2.0)
        XCTAssertFalse(
            toggle2.intersects(copy2),
            "source toggle chip must not overlap copy chip at 200% zoom")
    }

    func testTaskCheckboxRectScalesWithTextViewZoomFactor() throws {
        let markdown = """
            Header

            - [ ] Zoomable task
            """
        let (view1, _) = makeView(markdown, mode: .livePreview, zoomFactor: 1.0)
        let (view2, _) = makeView(markdown, mode: .livePreview, zoomFactor: 2.0)
        view1.setSelectedRange(NSRange(location: 0, length: 0))
        view2.setSelectedRange(NSRange(location: 0, length: 0))
        ensureLayout(view1)
        ensureLayout(view2)

        let box1 = try XCTUnwrap(fragments(in: view1).compactMap(\.checkboxRect).first)
        let box2 = try XCTUnwrap(fragments(in: view2).compactMap(\.checkboxRect).first)
        XCTAssertEqual(box2.width, box1.width * 2.0, accuracy: 1.0)
        XCTAssertEqual(box2.height, box1.height * 2.0, accuracy: 1.0)
    }
}
