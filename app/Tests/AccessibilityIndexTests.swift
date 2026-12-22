//
//  AccessibilityIndexTests.swift
//  MarkDevKitTests
//
//  Tests for DocumentAccessibilityIndex, live NSAccessibility exposure across
//  Live Preview / Reading / Quick Look read-only surfaces, DocumentFocusManager,
//  zoom-aware decoration & control scaling, and GraphView keyboard navigation.
//

import AppKit
import CoreText
import XCTest

@testable import MarkDevKit

@MainActor
final class AccessibilityIndexTests: XCTestCase {

    // MARK: - DocumentAccessibilityIndex & NSAccessibility Tree

    func testIndexCoversTasksCalloutsCodeMathImagesEmbedsAndHTMLTables() throws {
        let markdown = """
            # Overview

            - [ ] Ship accessibility index
            - [x] Verify focus rings

            > [!note]+ Expandable details
            > Hidden body line.

            > [!tip] Fixed tip
            > Always visible.

            ```swift
            let x = 1
            ```

            $$
            a^2 + b^2 = c^2
            $$

            ![Diagram alt](diagram.png)

            ![[Embedded Note]]

            <table>
              <tr><th>Name</th><th>Link</th></tr>
              <tr><td>MarkDev</td><td><a href="https://example.com">Docs</a></td></tr>
            </table>
            """

        let view = makeView(markdown, mode: .livePreview)
        let index = view.accessibilityIndex

        // Deterministic document order: top-level nodes are sorted by UTF-16 offset.
        let locations = index.nodes.map(\.range.location)
        XCTAssertEqual(locations, locations.sorted(), "Top-level nodes must be in document order")

        // Tasks
        let tasks = index.nodes.filter {
            if case .task = $0.kind { return true }
            return false
        }
        try requireCount(tasks, 2)
        XCTAssertEqual(tasks[0].accessibilityRole, .checkBox)
        XCTAssertEqual(tasks[0].value, "unchecked")
        XCTAssertTrue(tasks[0].isInteractive)
        XCTAssertTrue(tasks[0].isActionable)
        XCTAssertTrue(tasks[0].label.contains("Ship accessibility index"))

        XCTAssertEqual(tasks[1].value, "checked")
        XCTAssertTrue(tasks[1].label.contains("Verify focus rings"))

        // Callouts (foldable + fixed)
        let callouts = index.nodes.filter {
            if case .callout = $0.kind { return true }
            return false
        }
        try requireCount(callouts, 2)
        XCTAssertEqual(callouts[0].accessibilityRole, .disclosureTriangle)
        XCTAssertTrue(callouts[0].isInteractive)
        XCTAssertTrue(callouts[0].isActionable)
        XCTAssertEqual(callouts[0].value, "expanded")
        XCTAssertEqual(callouts[1].accessibilityRole, .group)
        XCTAssertFalse(callouts[1].isInteractive)

        // Code block + copy button child
        let codeBlock = try XCTUnwrap(index.nodes.first {
            if case .codeBlock = $0.kind { return true }
            return false
        })
        XCTAssertEqual(codeBlock.accessibilityRole, .group)
        XCTAssertTrue(codeBlock.label.localizedCaseInsensitiveContains("swift"))
        let copyButton = try XCTUnwrap(codeBlock.children.first {
            if case .blockControl(let control, _) = $0.kind { return control == .copy }
            return false
        })
        XCTAssertEqual(copyButton.accessibilityRole, .button)
        XCTAssertTrue(copyButton.isInteractive)
        XCTAssertTrue(copyButton.isActionable)

        // Math formula
        let mathNode = try XCTUnwrap(index.nodes.first {
            if case .math = $0.kind { return true }
            return false
        })
        XCTAssertEqual(mathNode.accessibilityRole, .image)

        // Image and note embed
        let imageNode = try XCTUnwrap(index.nodes.first {
            if case .image = $0.kind { return true }
            return false
        })
        XCTAssertEqual(imageNode.accessibilityRole, .image)
        XCTAssertTrue(imageNode.label.contains("Diagram alt"))

        let embedNode = try XCTUnwrap(index.nodes.first {
            if case .noteEmbed = $0.kind { return true }
            return false
        })
        XCTAssertEqual(embedNode.accessibilityRole, .group)
        XCTAssertTrue(embedNode.label.contains("Embedded Note"))

        // HTML table with rows, cells, and link
        let tableNode = try XCTUnwrap(index.nodes.first {
            if case .htmlTable = $0.kind { return true }
            return false
        })
        XCTAssertEqual(tableNode.accessibilityRole, .table)
        let rowNodes = tableNode.children.filter {
            if case .htmlTableRow = $0.kind { return true }
            return false
        }
        try requireCount(rowNodes, 2)
        try requireCount(rowNodes[0].children, 2)
        XCTAssertEqual(rowNodes[0].children[0].accessibilityRole, .cell)
        // The link belongs to the cell that holds it, so VoiceOver reaches it
        // in that column; the keyboard reaches it through the flat list.
        try requireCount(rowNodes[1].children, 2)
        let linkCell = rowNodes[1].children[1]
        XCTAssertEqual(linkCell.label, "Docs")
        let linkNodes = linkCell.children.filter {
            if case .htmlLink = $0.kind { return true }
            return false
        }
        try requireCount(linkNodes, 1)
        XCTAssertEqual(linkNodes[0].label, "Docs")
        XCTAssertEqual(linkNodes[0].value, "https://example.com")
        XCTAssertEqual(linkNodes[0].accessibilityRole, .link)
        XCTAssertTrue(linkNodes[0].isInteractive)
        XCTAssertEqual(
            index.interactiveNodes.filter { $0.accessibilityRole == .link }, linkNodes,
            "the table's one link must be reachable by keyboard, once")

        // Live NSAccessibility projection matches the index.
        let children = try XCTUnwrap(view.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(
            children.compactMap { ($0 as? DocumentAccessibilityElement)?.node.id },
            index.nodes.map(\.id))
        // What is left is AppKit's: the text view reports its own links, here
        // the one the embed's source line carries.
        XCTAssertEqual(
            children.filter { !($0 is DocumentAccessibilityElement) }
                .map { $0.accessibilityRole() },
            [.link])
        let tableElement = try XCTUnwrap(children.first { $0.accessibilityRole() == .table })
        let exposedRows = (tableElement.accessibilityChildren() as? [NSAccessibilityElement]) ?? []
        XCTAssertGreaterThanOrEqual(exposedRows.count, 2)

        // Lazy geometry resolves non-empty view rects for indexed nodes.
        let taskRect = try XCTUnwrap(view.accessibilityViewRect(for: tasks[0]))
        XCTAssertGreaterThan(taskRect.width, 0)
        XCTAssertGreaterThan(taskRect.height, 0)
    }

    func testQuickLookAndPreviewReadOnlyExposeSameStructureWithoutMutatingActions() throws {
        let markdown = """
            - [ ] Read-only task

            ```swift
            print("hi")
            ```
            """

        // Direct index with isQuickLook: true disables mutating actions.
        let parsed = ParsedDocument.parse(markdown)
        let rendered = RenderedBlocks(document: parsed, text: markdown as NSString)
        let quickLookIndex = DocumentAccessibilityIndex(
            document: parsed,
            rendered: rendered,
            text: markdown as NSString,
            mode: .reading,
            hidden: .none,
            toggledCallouts: [],
            toggledFailedBlocks: [],
            isQuickLook: true)

        let qlTask = try XCTUnwrap(quickLookIndex.nodes.first {
            if case .task = $0.kind { return true }
            return false
        })
        XCTAssertEqual(qlTask.accessibilityRole, .checkBox)
        XCTAssertFalse(qlTask.isActionable, "Quick Look must not allow mutating task actions")

        let qlCode = try XCTUnwrap(quickLookIndex.nodes.first {
            if case .codeBlock = $0.kind { return true }
            return false
        })
        XCTAssertTrue(qlCode.children.isEmpty, "Quick Look omits pasteboard/zoom block controls")

        // MarkdownPreviewController exposes the same NSAccessibility children in reading mode.
        let preview = MarkdownPreviewController()
        preview.view.frame = NSRect(x: 0, y: 0, width: 640, height: 600)
        preview.show(markdown, directory: nil)
        let previewTextView = try XCTUnwrap(preview.view.documentView as? MarkdownTextView)
        previewTextView.textLayoutManager?.ensureLayout(
            for: previewTextView.textLayoutManager!.documentRange)

        let previewChildren = try XCTUnwrap(
            previewTextView.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertTrue(previewChildren.contains { $0.accessibilityRole() == .checkBox })
        XCTAssertTrue(previewChildren.contains { $0.accessibilityRole() == .group })

        // Reading mode does not mutate tasks on action.
        let taskNode = try XCTUnwrap(previewTextView.accessibilityIndex.nodes.first {
            if case .task = $0.kind { return true }
            return false
        })
        XCTAssertFalse(taskNode.isActionable)
        XCTAssertFalse(previewTextView.performAccessibilityAction(for: taskNode))
        XCTAssertTrue(previewTextView.markdown.contains("- [ ] Read-only task"))
    }

    // MARK: - DocumentFocusManager & Keyboard Activation

    func testFocusManagerTraversesWrapsAndReconciles() throws {
        let markdown = """
            - [ ] First task
            - [ ] Second task

            ```swift
            let a = 1
            ```
            """
        let view = makeView(markdown, mode: .livePreview)
        let index = view.accessibilityIndex
        XCTAssertGreaterThanOrEqual(index.interactiveNodes.count, 3)

        let manager = DocumentFocusManager()
        XCTAssertFalse(manager.isActive)

        // Forward traversal wraps around cleanly.
        let first = try XCTUnwrap(manager.focusNext(in: index))
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(first.id, index.interactiveNodes[0].id)

        let second = try XCTUnwrap(manager.focusNext(in: index))
        XCTAssertEqual(second.id, index.interactiveNodes[1].id)

        // Backward traversal returns to the first element, then wraps to the last.
        let backToFirst = try XCTUnwrap(manager.focusPrevious(in: index))
        XCTAssertEqual(backToFirst.id, first.id)

        let wrappedToLast = try XCTUnwrap(manager.focusPrevious(in: index))
        XCTAssertEqual(wrappedToLast.id, index.interactiveNodes.last?.id)

        // Reconciling with an empty index clears stale focus.
        manager.reconcile(with: .empty)
        XCTAssertFalse(manager.isActive)
        XCTAssertNil(manager.focusedNodeID)
    }

    func testKeyboardActivationTogglesTaskAndPreservesNormalEditingWhenInactive() throws {
        let markdown = """
            - [ ] Toggle me

            > [!note]+ Collapsible
            > Details
            """
        let view = makeView(markdown, mode: .livePreview)
        XCTAssertFalse(view.focusManager.isActive)

        // Focus first interactive element (the task checkbox) and activate it.
        XCTAssertNotNil(view.focusNextInteractiveElement())
        XCTAssertTrue(view.focusManager.isActive)
        XCTAssertTrue(view.activateFocusedInteractiveElement())
        XCTAssertTrue(view.markdown.contains("- [x] Toggle me"))

        // Index updates to reflect checked state.
        let updatedTask = try XCTUnwrap(view.accessibilityIndex.nodes.first {
            if case .task = $0.kind { return true }
            return false
        })
        XCTAssertEqual(updatedTask.value, "checked")

        // Move focus to the foldable callout and activate it to fold.
        XCTAssertNotNil(view.focusNextInteractiveElement())
        XCTAssertTrue(view.activateFocusedInteractiveElement())
        let foldedCallout = try XCTUnwrap(view.accessibilityIndex.nodes.first {
            if case .callout = $0.kind { return true }
            return false
        })
        XCTAssertEqual(foldedCallout.value, "collapsed")

        // Clearing focus returns to inactive editing state.
        view.clearInteractiveFocus()
        XCTAssertFalse(view.focusManager.isActive)

        // Direct caret-based task toggle works even when interactive focus is inactive.
        view.setSelectedRange(NSRange(location: 6, length: 0))
        XCTAssertTrue(view.toggleTaskAtCaretOrFocus())
        XCTAssertTrue(view.markdown.contains("- [ ] Toggle me"))
    }

    // MARK: - Zoom Scaling (WCAG 2.2 SC 1.4.4)

    func testDecorationsMetricsAndBlockControlsScaleUpTo200Percent() {
        let baseTheme = EditorTheme.standard
        let zoomedTheme = baseTheme.scaled(by: 2.0)
        let clampedTheme = baseTheme.scaled(by: 4.0)

        XCTAssertEqual(baseTheme.scaleFactor, 1.0, accuracy: 0.001)
        XCTAssertEqual(zoomedTheme.scaleFactor, 2.0, accuracy: 0.001)
        XCTAssertEqual(clampedTheme.scaleFactor, 3.0, accuracy: 0.001)

        // BlockDecorationPalette fonts scale with zoomFactor up to 2.0.
        let basePalette = BlockDecorationPalette(theme: baseTheme)
        let zoomedPalette = BlockDecorationPalette(theme: zoomedTheme)
        XCTAssertEqual(
            CTFontGetSize(zoomedPalette.labelFont),
            CTFontGetSize(basePalette.labelFont) * 2.0,
            accuracy: 0.01)
        XCTAssertEqual(
            CTFontGetSize(zoomedPalette.failureFont),
            CTFontGetSize(basePalette.failureFont) * 2.0,
            accuracy: 0.01)

        // MarkdownLayoutFragment.Metrics scale with zoomFactor up to 2.0.
        XCTAssertEqual(
            MarkdownLayoutFragment.Metrics.checkboxSide(scale: 2.0),
            MarkdownLayoutFragment.Metrics.checkboxSide * 2.0,
            accuracy: 0.01)
        XCTAssertEqual(
            MarkdownLayoutFragment.Metrics.checkboxGutter(scale: 2.0),
            MarkdownLayoutFragment.Metrics.checkboxGutter * 2.0,
            accuracy: 0.01)
        XCTAssertEqual(
            MarkdownLayoutFragment.Metrics.labelHeight(scale: 2.0),
            MarkdownLayoutFragment.Metrics.labelHeight * 2.0,
            accuracy: 0.01)
        // Clamped above 3.0.
        XCTAssertEqual(
            MarkdownLayoutFragment.Metrics.checkboxSide(scale: 4.0),
            MarkdownLayoutFragment.Metrics.checkboxSide(scale: 3.0),
            accuracy: 0.01)

        // BlockControlLayout chip geometry scales with zoomFactor up to 2.0.
        let panel = CGRect(x: 0, y: 0, width: 400, height: 120)
        let content = CGRect(x: 10, y: 20, width: 300, height: 80)
        let baseCopy = BlockControlLayout.copyRect(inPanel: panel, stripHeight: 24, scale: 1.0)
        let zoomedCopy = BlockControlLayout.copyRect(inPanel: panel, stripHeight: 48, scale: 2.0)
        XCTAssertEqual(zoomedCopy.width, baseCopy.width * 2.0, accuracy: 0.01)
        XCTAssertEqual(zoomedCopy.height, baseCopy.height * 2.0, accuracy: 0.01)

        let baseZoom = BlockControlLayout.zoomRect(
            forContent: content, inPanel: panel, scale: 1.0)
        let zoomedZoom = BlockControlLayout.zoomRect(
            forContent: content, inPanel: panel, scale: 2.0)
        XCTAssertEqual(zoomedZoom.width, baseZoom.width * 2.0, accuracy: 0.01)
        XCTAssertEqual(zoomedZoom.height, baseZoom.height * 2.0, accuracy: 0.01)

        let baseToggle = BlockControlLayout.sourceToggleRect(
            inFailurePanel: panel, width: 40, scale: 1.0)
        let zoomedToggle = BlockControlLayout.sourceToggleRect(
            inFailurePanel: panel, width: 80, scale: 2.0)
        XCTAssertEqual(zoomedToggle.height, baseToggle.height * 2.0, accuracy: 0.01)
        XCTAssertGreaterThan(zoomedToggle.width, baseToggle.width)

        let baseHit = BlockControlLayout.hitArea(of: baseCopy, scale: 1.0)
        let zoomedHit = BlockControlLayout.hitArea(of: zoomedCopy, scale: 2.0)
        XCTAssertGreaterThan(zoomedHit.width, baseHit.width)
        XCTAssertGreaterThan(zoomedHit.height, baseHit.height)
    }

    // MARK: - GraphView Keyboard Navigation

    func testGraphKeyboardNavigatorStepsAndWrapsDeterministically() {
        let nodes = [
            VaultGraphNode(path: "a.md", title: "A", tags: [], degree: 3, depth: 0, x: 0, y: 0),
            VaultGraphNode(path: "b.md", title: "B", tags: [], degree: 2, depth: 1, x: 1, y: 0),
            VaultGraphNode(path: "c.md", title: "C", tags: [], degree: 1, depth: 1, x: 0, y: 1),
        ]

        // Empty graph produces nil.
        XCTAssertNil(GraphKeyboardNavigator.step(in: [], current: nil, delta: 1))

        // Stepping from nil selects first (forward) or last (backward).
        XCTAssertEqual(GraphKeyboardNavigator.step(in: nodes, current: nil, delta: 1), "a.md")
        XCTAssertEqual(GraphKeyboardNavigator.step(in: nodes, current: nil, delta: -1), "c.md")

        // Forward traversal wraps from last to first.
        XCTAssertEqual(GraphKeyboardNavigator.step(in: nodes, current: "a.md", delta: 1), "b.md")
        XCTAssertEqual(GraphKeyboardNavigator.step(in: nodes, current: "b.md", delta: 1), "c.md")
        XCTAssertEqual(GraphKeyboardNavigator.step(in: nodes, current: "c.md", delta: 1), "a.md")

        // Backward traversal wraps from first to last.
        XCTAssertEqual(GraphKeyboardNavigator.step(in: nodes, current: "a.md", delta: -1), "c.md")
        XCTAssertEqual(GraphKeyboardNavigator.step(in: nodes, current: "c.md", delta: -1), "b.md")
    }

    // MARK: - Helpers

    private func makeView(
        _ markdown: String,
        mode: EditorMode,
        width: CGFloat = 640,
        height: CGFloat = 900
    ) -> MarkdownTextView {
        let view = MarkdownTextView.make()
        view.mode = mode
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.setMarkdown(markdown)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        view.layoutSubtreeIfNeeded()
        return view
    }
}
