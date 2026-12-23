//
//  TypographySynchronizationTests.swift
//  MarkDevKitTests
//
//  Shared typography settings resolve identically across editor panes,
//  PeekPanel, and MarkdownPreviewController (Finder Quick Look).
//

import AppKit
import SwiftUI
import XCTest

@testable import MarkDevKit

@MainActor
final class TypographySynchronizationTests: XCTestCase {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "markdev.typography.sync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    func testTypographyStorePersistsAndClampsFontScaleAndDynamicType() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TypographySettingsStore(defaults: defaults)
        store.themePreset = .serif
        store.fontScale = 1.8
        store.useDynamicType = true

        XCTAssertEqual(EditorPreferences.storedThemePreset(in: defaults), .serif)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 1.8, accuracy: 0.001)
        XCTAssertTrue(EditorPreferences.storedUseDynamicType(in: defaults))

        store.fontScale = 5.0
        XCTAssertEqual(store.fontScale, 3.0, accuracy: 0.001)
        store.fontScale = 0.2
        XCTAssertEqual(store.fontScale, 0.6, accuracy: 0.001)

        let reloaded = TypographySettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.themePreset, .serif)
        XCTAssertEqual(reloaded.fontScale, 0.6, accuracy: 0.001)
        XCTAssertTrue(reloaded.useDynamicType)
    }

    func testZoomStepActionsUpdateSharedStoreWithinBounds() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TypographySettingsStore(defaults: defaults)
        XCTAssertEqual(store.fontScale, 1.0, accuracy: 0.001)

        store.zoomIn()
        XCTAssertEqual(store.fontScale, 1.1, accuracy: 0.001)

        store.zoomOut()
        XCTAssertEqual(store.fontScale, 1.0, accuracy: 0.001)

        store.fontScale = 2.95
        store.zoomIn()
        XCTAssertEqual(store.fontScale, 3.0, accuracy: 0.001)

        store.resetZoom()
        XCTAssertEqual(store.fontScale, 1.0, accuracy: 0.001)
    }

    func testDynamicTypeResolutionTracksPreferredBodySizeAndCombinesWithScale() {
        let baseTheme = EditorTheme.resolved(
            preset: .serif,
            fontScale: 1.0,
            useDynamicType: true,
            dynamicBodyPointSize: 18)
        XCTAssertEqual(baseTheme.bodyFont.pointSize, 18, accuracy: 0.01)
        XCTAssertEqual(baseTheme.bodyFont.fontName, EditorTheme.serif.bodyFont.fontName)

        let scaledTheme = EditorTheme.resolved(
            preset: .serif,
            fontScale: 2.0,
            useDynamicType: true,
            dynamicBodyPointSize: 18)
        XCTAssertEqual(scaledTheme.bodyFont.pointSize, 36, accuracy: 0.01)
        XCTAssertEqual(scaledTheme.monoFont.pointSize, baseTheme.monoFont.pointSize * 2, accuracy: 1.0)
    }

    func testTwoHundredPercentScalingSynchronizesAcrossEditorPeekAndPreview() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TypographySettingsStore(defaults: defaults)
        store.themePreset = .serif
        store.fontScale = 2.0
        store.useDynamicType = false

        let resolved = store.resolvedTheme
        let expectedBodySize = (EditorTheme.serif.bodyFont.pointSize * 2.0).rounded()
        XCTAssertEqual(resolved.bodyFont.pointSize, expectedBodySize, accuracy: 0.01)
        XCTAssertEqual(resolved.bodyFont.fontName, EditorTheme.serif.bodyFont.fontName)

        // Editor surface
        let editorView = MarkdownTextView.make(theme: resolved)
        editorView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        editorView.setMarkdown("# Heading\n\nBody paragraph.\n")
        let editorStorage = try XCTUnwrap(editorView.textStorage)
        let editorBodyRange = (editorStorage.string as NSString).range(of: "Body paragraph.")
        let editorBodyFont = try XCTUnwrap(
            editorStorage.attribute(.font, at: editorBodyRange.location, effectiveRange: nil) as? NSFont)

        // Peek panel
        let peek = PeekPanel(
            url: URL(fileURLWithPath: "/tmp/note.md"),
            theme: resolved)
        XCTAssertEqual(peek.resolvedTheme.bodyFont.pointSize, expectedBodySize, accuracy: 0.01)
        XCTAssertEqual(peek.resolvedTheme.bodyFont.fontName, EditorTheme.serif.bodyFont.fontName)

        // Quick Look preview surface reading from shared defaults
        let quickLookTheme = TypographySettingsStore.resolvedThemeFromDefaults(defaults)
        let preview = MarkdownPreviewController(theme: quickLookTheme)
        preview.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        preview.show("# Heading\n\nBody paragraph.\n", directory: nil, theme: quickLookTheme)

        let previewTextView = try XCTUnwrap(preview.view.documentView as? MarkdownTextView)
        let previewStorage = try XCTUnwrap(previewTextView.textStorage)
        let previewBodyRange = (previewStorage.string as NSString).range(of: "Body paragraph.")
        let previewBodyFont = try XCTUnwrap(
            previewStorage.attribute(.font, at: previewBodyRange.location, effectiveRange: nil) as? NSFont)

        XCTAssertEqual(editorBodyFont.pointSize, expectedBodySize, accuracy: 0.01)
        XCTAssertEqual(previewBodyFont.pointSize, expectedBodySize, accuracy: 0.01)
        XCTAssertEqual(editorBodyFont.fontName, previewBodyFont.fontName)
    }

    func testMarkdownPreviewRefreshesThemeAndLayoutAcrossConsecutiveFiles() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TypographySettingsStore(defaults: defaults)
        store.themePreset = .standard
        store.fontScale = 1.0

        let preview = MarkdownPreviewController(
            theme: TypographySettingsStore.resolvedThemeFromDefaults(defaults))
        preview.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        preview.show("First document body.", directory: nil)

        let textView = try XCTUnwrap(preview.view.documentView as? MarkdownTextView)
        let firstFont = try XCTUnwrap(
            textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(firstFont.pointSize, EditorTheme.standard.bodyFont.pointSize, accuracy: 0.01)

        // User changes preferences in MarkDev; Quick Look reuses the controller for the next file.
        store.themePreset = .mono
        store.fontScale = 2.0
        let updatedTheme = TypographySettingsStore.resolvedThemeFromDefaults(defaults)
        preview.show("Second document body.", directory: nil, theme: updatedTheme)

        let secondFont = try XCTUnwrap(
            textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(
            secondFont.pointSize,
            (EditorTheme.mono.bodyFont.pointSize * 2.0).rounded(),
            accuracy: 0.01)
        XCTAssertEqual(secondFont.fontName, EditorTheme.mono.bodyFont.fontName)
    }
}
