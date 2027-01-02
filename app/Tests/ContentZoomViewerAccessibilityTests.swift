//
//  ContentZoomViewerAccessibilityTests.swift
//  MarkDevKitTests
//
//  VoiceOver labels, keyboard-focusable zoom toolbar buttons, keyboard
//  shortcuts, and source description inspection in ContentZoomViewer.
//

import AppKit
import XCTest

@testable import MarkDevKit

@MainActor
final class ContentZoomViewerAccessibilityTests: XCTestCase {
    func testStructuredAccessibilityLabelsAndSourceDescriptionsCoverAllRenderedBlockKinds() {
        let imageWithAlt = RenderedBlock(kind: .image(alt: "Architecture overview"), source: "docs/arch.png")
        XCTAssertEqual(
            ZoomedContent.accessibilityLabel(for: imageWithAlt),
            "Image: Architecture overview")
        let imageDesc = ZoomedContent.sourceDescription(for: imageWithAlt)
        XCTAssertTrue(imageDesc.body.contains("Architecture overview"))
        XCTAssertTrue(imageDesc.body.contains("docs/arch.png"))

        let imageNoAlt = RenderedBlock(kind: .image(alt: ""), source: "assets/diagram.png")
        XCTAssertEqual(ZoomedContent.accessibilityLabel(for: imageNoAlt), "Image: diagram.png")

        let math = RenderedBlock(kind: .math, source: "E = mc^2")
        XCTAssertEqual(ZoomedContent.accessibilityLabel(for: math), "Math equation: E = mc^2")
        XCTAssertEqual(ZoomedContent.sourceDescription(for: math).heading, "LaTeX Source")
        XCTAssertEqual(ZoomedContent.sourceDescription(for: math).body, "E = mc^2")

        let diagram = RenderedBlock(kind: .diagram, source: "graph TD\n  A --> B")
        XCTAssertEqual(ZoomedContent.accessibilityLabel(for: diagram), "Mermaid diagram: graph TD")
        XCTAssertEqual(ZoomedContent.sourceDescription(for: diagram).heading, "Mermaid Diagram Source")
        XCTAssertEqual(ZoomedContent.sourceDescription(for: diagram).body, "graph TD\n  A --> B")

        let embed = RenderedBlock(kind: .noteEmbed(title: "Design Spec"), source: "Design Spec")
        XCTAssertEqual(ZoomedContent.accessibilityLabel(for: embed), "Embedded note: Design Spec")

        let comment = RenderedBlock(kind: .htmlComment, source: "<!-- hidden -->")
        XCTAssertEqual(ZoomedContent.accessibilityLabel(for: comment), "HTML comment")
    }

    func testImageViewExposesImageRoleAndLabelAcrossShowAndAppearanceSwap() throws {
        let originalAppAppearance = NSApp?.appearance
        defer { NSApp?.appearance = originalAppAppearance }
        NSApp?.appearance = NSAppearance(named: .aqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let viewer = ContentZoomViewer()
        defer { viewer.dismiss() }

        var appearance = SemanticPalette.Appearance.light
        let block = RenderedBlock(kind: .math, source: "\\int_0^1 x^2 \\, dx")
        XCTAssertTrue(
            viewer.present(block, documentDirectory: nil) {
                (appearance.isDark ? NSColor.white : NSColor.black, appearance)
            })

        let imageView = viewer.imageViewForTesting
        XCTAssertTrue(imageView.isAccessibilityElement())
        XCTAssertEqual(imageView.accessibilityRole(), .image)
        XCTAssertEqual(
            imageView.accessibilityLabel(),
            "Math equation: \\int_0^1 x^2 \\, dx")

        // Flip appearance to exercise swapImage(to:) and verify accessibility persists.
        appearance = .dark
        NSApp?.appearance = NSAppearance(named: .darkAqua)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertTrue(imageView.isAccessibilityElement())
        XCTAssertEqual(imageView.accessibilityRole(), .image)
        XCTAssertEqual(
            imageView.accessibilityLabel(),
            "Math equation: \\int_0^1 x^2 \\, dx")
    }

    func testZoomToolbarButtonsKeyboardShortcutsAndVoiceOverAnnouncements() throws {
        let viewer = ContentZoomViewer()
        defer { viewer.dismiss() }

        let block = RenderedBlock(kind: .math, source: "a^2 + b^2 = c^2")
        XCTAssertTrue(
            viewer.present(block, documentDirectory: nil, textColor: .labelColor, dark: false))

        let scrollView = try XCTUnwrap(viewer.scrollViewForTesting)
        let zoomOutButton = try XCTUnwrap(viewer.zoomOutButtonForTesting)
        let zoomInButton = try XCTUnwrap(viewer.zoomInButtonForTesting)
        let fitButton = try XCTUnwrap(viewer.fitButtonForTesting)
        let actualSizeButton = try XCTUnwrap(viewer.actualSizeButtonForTesting)
        let sourceButton = try XCTUnwrap(viewer.sourceButtonForTesting)
        let readout = try XCTUnwrap(viewer.magnificationLabelForTesting)

        // Verify VoiceOver labels and key-view loop wiring.
        XCTAssertEqual(zoomOutButton.accessibilityLabel(), "Zoom Out")
        XCTAssertEqual(zoomInButton.accessibilityLabel(), "Zoom In")
        XCTAssertEqual(fitButton.accessibilityLabel(), "Fit to Window")
        XCTAssertEqual(actualSizeButton.accessibilityLabel(), "Actual Size")
        XCTAssertEqual(sourceButton.accessibilityLabel(), "Source Description")
        let loop: [NSView] = [
            scrollView, zoomOutButton, zoomInButton, fitButton, actualSizeButton, sourceButton,
        ]
        assertKeyViewLoop(loop, in: scrollView)

        // The viewer is reused: a second block and a reopened window keep it.
        XCTAssertTrue(
            viewer.present(
                RenderedBlock(kind: .math, source: "x"), documentDirectory: nil,
                textColor: .labelColor, dark: false))
        assertKeyViewLoop(loop, in: scrollView)
        viewer.dismiss()
        XCTAssertTrue(
            viewer.present(block, documentDirectory: nil, textColor: .labelColor, dark: false))
        assertKeyViewLoop(loop, in: scrollView)

        // Toolbar buttons adjust magnification, update readout, and announce to VoiceOver.
        actualSizeButton.performClick(nil)
        XCTAssertEqual(scrollView.magnification, 1.0, accuracy: 0.01)
        XCTAssertEqual(readout.stringValue, "100%")
        XCTAssertEqual(viewer.lastAnnouncementForTesting, "Zoom 100%")

        zoomInButton.performClick(nil)
        XCTAssertEqual(scrollView.magnification, 1.25, accuracy: 0.01)
        XCTAssertEqual(readout.stringValue, "125%")
        XCTAssertEqual(viewer.lastAnnouncementForTesting, "Zoom 125%")

        zoomOutButton.performClick(nil)
        XCTAssertEqual(scrollView.magnification, 1.0, accuracy: 0.01)
        XCTAssertEqual(readout.stringValue, "100%")

        // Keyboard shortcuts stay synchronized with the toolbar readout.
        XCTAssertTrue(scrollView.handleKeyCharacters("+"))
        XCTAssertEqual(scrollView.magnification, 1.25, accuracy: 0.01)
        XCTAssertEqual(readout.stringValue, "125%")

        XCTAssertTrue(scrollView.handleKeyCharacters("-"))
        XCTAssertEqual(scrollView.magnification, 1.0, accuracy: 0.01)

        XCTAssertTrue(scrollView.handleKeyCharacters("0"))
        XCTAssertLessThanOrEqual(scrollView.magnification, 1.0)
        XCTAssertNotNil(viewer.lastAnnouncementForTesting)

        XCTAssertTrue(scrollView.handleKeyCharacters("1"))
        XCTAssertEqual(scrollView.magnification, 1.0, accuracy: 0.01)
        XCTAssertEqual(readout.stringValue, "100%")
    }

    /// Asserts that `views` follow one another in the window's key view loop
    /// and that the last leads back to the first.
    ///
    /// AppKit threads a scroll view's own clip view and document between it and
    /// the view set as its `nextKeyView`, so those are stepped over; anything
    /// else in between means the order is not the one the viewer asked for.
    private func assertKeyViewLoop(
        _ views: [NSView], in scrollView: NSScrollView,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for (index, view) in views.enumerated() {
            let expected = views[(index + 1) % views.count]
            var next = view.nextKeyView
            while let inner = next, inner !== scrollView, inner.isDescendant(of: scrollView) {
                next = inner.nextKeyView
            }
            XCTAssertTrue(
                next === expected,
                "key view \(index) leads to \(String(describing: next)), not \(expected)",
                file: file, line: line)
        }
    }

    /// What the reader sees and types into: a window with room for the picture
    /// and every button, holding the keyboard.
    func testViewerWindowShowsItsContentAndTakesTheKeyboard() throws {
        for block in [
            RenderedBlock(kind: .math, source: "a^2 + b^2 = c^2"),
            RenderedBlock(kind: .diagram, source: "flowchart LR\n  A --> B"),
            RenderedBlock(kind: .diagram, source: "not a diagram !!!"),
        ] {
            let viewer = ContentZoomViewer()
            defer { viewer.dismiss() }
            _ = viewer.present(
                block, documentDirectory: nil, textColor: .labelColor, dark: false)

            let scrollView = try XCTUnwrap(viewer.scrollViewForTesting)
            let window = try XCTUnwrap(scrollView.window)
            let content = try XCTUnwrap(window.contentView)
            XCTAssertGreaterThanOrEqual(content.frame.width, 420, block.source)
            XCTAssertGreaterThanOrEqual(scrollView.frame.width, 420, block.source)
            XCTAssertGreaterThanOrEqual(scrollView.frame.height, 150, block.source)
            for button in [
                viewer.zoomOutButtonForTesting, viewer.zoomInButtonForTesting,
                viewer.fitButtonForTesting, viewer.actualSizeButtonForTesting,
                viewer.sourceButtonForTesting,
            ] {
                let button = try XCTUnwrap(button)
                XCTAssertTrue(
                    content.bounds.contains(button.convert(button.bounds, to: content)),
                    "\(button.title) is cut off by the window for \(block.source)")
            }
            XCTAssertTrue(
                window.firstResponder === scrollView,
                "bare zoom keys reach the scroll view only while it is first responder; "
                    + "it is \(String(describing: window.firstResponder))")
        }
    }

    func testSourcePopoverExposesFullLatexAndMermaidSource() throws {
        let viewer = ContentZoomViewer()
        defer { viewer.dismiss() }

        let mermaidSource = "flowchart LR\n  Start --> Process --> Done"
        let diagram = RenderedBlock(kind: .diagram, source: mermaidSource)
        XCTAssertTrue(
            viewer.present(diagram, documentDirectory: nil, textColor: .labelColor, dark: false))

        let sourceButton = try XCTUnwrap(viewer.sourceButtonForTesting)
        sourceButton.performClick(nil)

        XCTAssertEqual(viewer.sourcePopoverForTesting?.isShown, true)
        XCTAssertEqual(viewer.sourceTextForTesting, mermaidSource)

        // Switching to a math equation updates the source description.
        let latexSource = "\\sum_{n=1}^{\\infty} \\frac{1}{n^2} = \\frac{\\pi^2}{6}"
        let math = RenderedBlock(kind: .math, source: latexSource)
        XCTAssertTrue(
            viewer.present(math, documentDirectory: nil, textColor: .labelColor, dark: false))
        sourceButton.performClick(nil)
        XCTAssertEqual(viewer.sourceTextForTesting, latexSource)
    }
}
