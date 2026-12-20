//
//  EditorPreferencesTests.swift
//  MarkDevKitTests
//
//  Persistent editor choices have one typed owner and resolve to real UI values.
//

import AppKit
import SwiftUI
import XCTest

@testable import MarkDevKit

@MainActor
final class EditorPreferencesTests: XCTestCase {
    func testEditorModeUsesTheWorkspacesExistingPersistenceKey() {
        XCTAssertEqual(EditorPreferences.Key.mode, "shell.editorMode")
        XCTAssertEqual(EditorPreferences.defaultMode, .livePreview)
    }

    func testStoredAppearanceDecodesKnownValuesAndFailsSafeForUnknownValues() {
        let suite = "markdev.preferences.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("dark", forKey: EditorPreferences.Key.appearance)
        XCTAssertEqual(EditorPreferences.storedAppearance(in: defaults), .dark)

        defaults.set("future-value", forKey: EditorPreferences.Key.appearance)
        XCTAssertEqual(EditorPreferences.storedAppearance(in: defaults), .system)
    }

    func testEveryThemePresetResolvesToItsEditorTheme() {
        XCTAssertEqual(
            EditorPreferences.ThemePreset.standard.theme.bodyFont.fontName,
            EditorTheme.standard.bodyFont.fontName)
        XCTAssertEqual(
            EditorPreferences.ThemePreset.serif.theme.bodyFont.fontName,
            EditorTheme.serif.bodyFont.fontName)
        XCTAssertEqual(
            EditorPreferences.ThemePreset.mono.theme.bodyFont.fontName,
            EditorTheme.mono.bodyFont.fontName)

        for preset in EditorPreferences.ThemePreset.allCases {
            let editor = MarkdownEditorView(text: .constant(""), theme: preset.theme)
            XCTAssertEqual(editor.theme.bodyFont.fontName, preset.theme.bodyFont.fontName)
            XCTAssertEqual(editor.theme.bodyFont.pointSize, preset.theme.bodyFont.pointSize)
        }
    }

    func testAppearanceValuesMapToTheExpectedApplicationAppearance() {
        XCTAssertNil(EditorPreferences.Appearance.system.nsAppearanceName(highContrast: false))
        XCTAssertEqual(EditorPreferences.Appearance.light.nsAppearanceName(highContrast: false), .aqua)
        XCTAssertEqual(EditorPreferences.Appearance.dark.nsAppearanceName(highContrast: false), .darkAqua)

        XCTAssertNil(EditorPreferences.Appearance.system.nsAppearanceName(highContrast: true))
        XCTAssertEqual(
            EditorPreferences.Appearance.light.nsAppearanceName(highContrast: true),
            .accessibilityHighContrastAqua)
        XCTAssertEqual(
            EditorPreferences.Appearance.dark.nsAppearanceName(highContrast: true),
            .accessibilityHighContrastDarkAqua)
    }

    func testAppearanceAppliesToTheApplicationAndSystemClearsTheOverride() {
        let application = NSApplication.shared
        let original = application.appearance
        defer { application.appearance = original }

        EditorPreferences.Appearance.dark.apply(to: application, highContrast: false)
        XCTAssertEqual(application.appearance?.name, .darkAqua)

        EditorPreferences.Appearance.system.apply(to: application, highContrast: false)
        XCTAssertNil(application.appearance)

        EditorPreferences.Appearance.dark.apply(to: application, highContrast: true)
        XCTAssertEqual(application.appearance?.name, .accessibilityHighContrastDarkAqua)

        EditorPreferences.Appearance.light.apply(to: application, highContrast: true)
        XCTAssertEqual(application.appearance?.name, .accessibilityHighContrastAqua)

        EditorPreferences.Appearance.system.apply(to: application, highContrast: true)
        XCTAssertNil(application.appearance)
    }

    func testAppearancePreservesHighContrastVariantsWhenIncreaseContrastIsActive() {
        XCTAssertNil(EditorPreferences.Appearance.system.nsAppearanceName(highContrast: true))
        XCTAssertEqual(
            EditorPreferences.Appearance.light.nsAppearanceName(highContrast: true),
            .accessibilityHighContrastAqua)
        XCTAssertEqual(
            EditorPreferences.Appearance.dark.nsAppearanceName(highContrast: true),
            .accessibilityHighContrastDarkAqua)

        let application = NSApplication.shared
        let original = application.appearance
        defer { application.appearance = original }

        EditorPreferences.Appearance.light.apply(to: application, highContrast: true)
        XCTAssertEqual(application.appearance?.name, .accessibilityHighContrastAqua)

        EditorPreferences.Appearance.dark.apply(to: application, highContrast: true)
        XCTAssertEqual(application.appearance?.name, .accessibilityHighContrastDarkAqua)
    }

    func testResolveSharedDefaultsFallsBackToStandardWhenSuiteUnavailable() {
        let standardSuite = "markdev.standard.\(UUID().uuidString)"
        let standard = UserDefaults(suiteName: standardSuite)!
        defer { standard.removePersistentDomain(forName: standardSuite) }

        let resolved = EditorPreferences.resolveSharedDefaults(
            suiteName: EditorPreferences.appGroupIdentifier,
            standard: standard,
            suiteFactory: { _ in nil })

        XCTAssertTrue(
            resolved === standard,
            "missing App Group containers must fall back cleanly to UserDefaults.standard")
    }

    func testAppGroupIdentifierComesFromTheBundleAndIsAbsentWhenUnsetOrEmpty() throws {
        func bundle(_ value: Any?) throws -> Bundle {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("markdev-appgroup-\(UUID().uuidString).bundle")
            let contents = root.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            var info: [String: Any] = [
                "CFBundleIdentifier": "dev.markdev.tests.\(UUID().uuidString)",
                "CFBundlePackageType": "BNDL",
            ]
            if let value { info[EditorPreferences.appGroupInfoKey] = value }
            let data = try PropertyListSerialization.data(
                fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return try XCTUnwrap(Bundle(url: root))
        }

        XCTAssertEqual(
            EditorPreferences.appGroupIdentifier(in: try bundle("ABCDE12345.dev.markdev.MarkDev")),
            "ABCDE12345.dev.markdev.MarkDev")
        // Ad-hoc builds expand MARKDEV_APP_GROUP to an empty string.
        XCTAssertNil(EditorPreferences.appGroupIdentifier(in: try bundle("")))
        XCTAssertNil(EditorPreferences.appGroupIdentifier(in: try bundle(nil)))
        XCTAssertNil(EditorPreferences.appGroupIdentifier(in: try bundle(42)))
    }

    func testResolveSharedDefaultsUsesStandardWhenTheBuildHasNoAppGroup() {
        var opened: [String] = []
        let resolved = EditorPreferences.resolveSharedDefaults(
            suiteName: nil,
            standard: .standard,
            suiteFactory: { name in
                opened.append(name)
                return UserDefaults(suiteName: name)
            })

        XCTAssertTrue(resolved === UserDefaults.standard)
        XCTAssertEqual(opened, [], "a build without an App Group must not open any group suite")
    }

    func testMigrationCopiesLegacyPreferencesOnceWithoutOverwritingExistingSuiteValues() {
        let legacySuite = "markdev.legacy.\(UUID().uuidString)"
        let groupSuite = "markdev.group.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: legacySuite)!
        let group = UserDefaults(suiteName: groupSuite)!
        defer {
            legacy.removePersistentDomain(forName: legacySuite)
            group.removePersistentDomain(forName: groupSuite)
        }

        legacy.set(EditorMode.reading.rawValue, forKey: EditorPreferences.Key.mode)
        legacy.set(EditorPreferences.ThemePreset.serif.rawValue, forKey: EditorPreferences.Key.themePreset)
        legacy.set(EditorPreferences.Appearance.dark.rawValue, forKey: EditorPreferences.Key.appearance)
        // Pre-existing value in destination must not be overwritten.
        group.set(EditorPreferences.Appearance.light.rawValue, forKey: EditorPreferences.Key.appearance)

        let resolved = EditorPreferences.resolveSharedDefaults(
            suiteName: groupSuite,
            standard: legacy,
            suiteFactory: { _ in group })

        XCTAssertTrue(resolved === group)
        XCTAssertEqual(EditorPreferences.storedMode(in: group), .reading)
        XCTAssertEqual(EditorPreferences.storedThemePreset(in: group), .serif)
        XCTAssertEqual(EditorPreferences.storedAppearance(in: group), .light)
        XCTAssertTrue(group.bool(forKey: EditorPreferences.Key.appGroupMigrationComplete))

        // Mutating legacy after one-time migration completes must not re-migrate.
        legacy.set(EditorPreferences.ThemePreset.mono.rawValue, forKey: EditorPreferences.Key.themePreset)
        let migratedAgain = EditorPreferences.migrateIfNeeded(from: legacy, to: group)
        XCTAssertFalse(migratedAgain)
        XCTAssertEqual(EditorPreferences.storedThemePreset(in: group), .serif)
    }

    func testStoredTypographyPreferencesDecodeAndClampSafely() {
        let suite = "markdev.typography.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(EditorPreferences.storedThemePreset(in: defaults), .standard)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 1.0, accuracy: 0.001)
        XCTAssertFalse(EditorPreferences.storedUseDynamicType(in: defaults))

        defaults.set("serif", forKey: EditorPreferences.Key.themePreset)
        defaults.set(2.0, forKey: EditorPreferences.Key.fontScale)
        defaults.set(true, forKey: EditorPreferences.Key.useDynamicType)

        XCTAssertEqual(EditorPreferences.storedThemePreset(in: defaults), .serif)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 2.0, accuracy: 0.001)
        XCTAssertTrue(EditorPreferences.storedUseDynamicType(in: defaults))

        defaults.set(10.0, forKey: EditorPreferences.Key.fontScale)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 3.0, accuracy: 0.001)

        defaults.set(0.1, forKey: EditorPreferences.Key.fontScale)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 0.6, accuracy: 0.001)

        defaults.set(-2.0, forKey: EditorPreferences.Key.fontScale)
        XCTAssertEqual(EditorPreferences.storedFontScale(in: defaults), 1.0, accuracy: 0.001)
    }
}
