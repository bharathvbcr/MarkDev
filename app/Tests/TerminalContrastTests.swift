//
//  TerminalContrastTests.swift
//  MarkDevKitTests
//
//  WCAG 2.2 contrast floors, live appearance/contrast flips, and zoom scaling
//  for the embedded terminal.
//

import AppKit
import SwiftTerm
import XCTest

@testable import MarkDevKit

@MainActor
final class TerminalContrastTests: XCTestCase {

    // MARK: - WCAG 2.2 relative luminance helpers (mirrors AppearanceTests)

    private struct RGBA {
        var r = 0.0, g = 0.0, b = 0.0, a = 1.0

        init(_ colour: CGColor) {
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            if let c = colour.converted(to: space, intent: .defaultIntent, options: nil)?.components {
                r = Double(c[0])
                g = Double(c[1])
                b = Double(c[2])
                a = c.count > 3 ? Double(c[3]) : 1.0
            }
        }

        init(_ colour: NSColor) {
            self.init(colour.cgColor)
        }

        init(_ colour: SwiftTerm.Color) {
            self.r = Double(colour.red) / 65535.0
            self.g = Double(colour.green) / 65535.0
            self.b = Double(colour.blue) / 65535.0
            self.a = 1.0
        }
    }

    /// WCAG 2.2 relative luminance.
    private func luminance(_ c: RGBA) -> Double {
        func linear(_ v: Double) -> Double {
            v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    private func contrastRatio(_ front: RGBA, _ back: RGBA) -> Double {
        let l1 = luminance(front)
        let l2 = luminance(back)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func assertPaletteMeetsFloor(
        theme: TerminalTheme,
        minimumContrast: Double,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let bg = RGBA(theme.background)
        XCTAssertEqual(
            bg.a, 1.0, accuracy: 0.001,
            "\(label): terminal background must remain opaque",
            file: file, line: line)

        let fg = RGBA(theme.foreground)
        let fgRatio = contrastRatio(fg, bg)
        XCTAssertGreaterThanOrEqual(
            fgRatio, minimumContrast,
            "\(label): default foreground contrast \(String(format: "%.2f", fgRatio)):1 < \(minimumContrast):1",
            file: file, line: line)

        XCTAssertEqual(
            theme.ansiColors.count, 16,
            "\(label): expected 16 ANSI colors",
            file: file, line: line)

        for (index, ansi) in theme.ansiColors.enumerated() {
            let ratio = contrastRatio(RGBA(ansi), bg)
            XCTAssertGreaterThanOrEqual(
                ratio, minimumContrast,
                "\(label): ANSI[\(index)] contrast \(String(format: "%.2f", ratio)):1 < \(minimumContrast):1",
                file: file, line: line)
        }
    }

    // MARK: - Palette contrast floors

    func testLightAndDarkPalettesMeetWCAGAA() throws {
        for (mode, expectedVariant) in [
            (SemanticPalette.Appearance.light, TerminalTheme.AppearanceVariant.light),
            (.dark, .dark),
        ] {
            try mode.withContrast {
                let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
                let theme = TerminalTheme.resolved(for: appearance)
                XCTAssertEqual(theme.variant, expectedVariant)
                assertPaletteMeetsFloor(theme: theme, minimumContrast: 4.5, label: "\(mode)")
            }
        }
    }

    func testHighContrastPalettesMeetWCAGAAA() throws {
        for (mode, expectedVariant) in [
            (SemanticPalette.Appearance.highContrastLight,
                TerminalTheme.AppearanceVariant.highContrastLight),
            (.highContrastDark, .highContrastDark),
        ] {
            try mode.withContrast {
                let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
                let theme = TerminalTheme.resolved(for: appearance)
                XCTAssertEqual(theme.variant, expectedVariant)
                assertPaletteMeetsFloor(theme: theme, minimumContrast: 7.0, label: "\(mode)")
            }
        }
    }

    func testDynamicTerminalBackgroundAndForegroundResolveAcrossAllFourAppearances() throws {
        try SemanticPalette.Appearance.forEach { mode in
            let floor = mode.isHighContrast ? 7.0 : 4.5
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            var resolvedBG = RGBA(NSColor.black)
            var resolvedFG = RGBA(NSColor.white)
            appearance.performAsCurrentDrawingAppearance {
                resolvedBG = RGBA(TerminalTheme.backgroundColor)
                resolvedFG = RGBA(TerminalTheme.foregroundColor)
            }
            XCTAssertEqual(
                resolvedBG.a, 1.0, accuracy: 0.001,
                "\(mode): dynamic background must be opaque")
            let ratio = contrastRatio(resolvedFG, resolvedBG)
            XCTAssertGreaterThanOrEqual(
                ratio, floor,
                "\(mode): dynamic fg/bg contrast \(String(format: "%.2f", ratio)):1 < \(floor):1")
        }
    }

    // MARK: - Live appearance flips without PTY restart

    func testLiveAppearanceAndContrastFlipsUpdateViewColorsWithoutRestartingProcess() throws {
        let session = TerminalSession.resolve(document: nil, vault: nil)
        let host = TerminalProcessHost(
            id: UUID(),
            session: session,
            generation: 0,
            onTitleChange: { _, _ in },
            onExit: { _, _ in },
            onLaunchFailure: { _, _ in })
        defer { host.end() }

        let terminalView = try XCTUnwrap(host.view as? MarkDevTerminalView)
        let initialPID = host.processIdentifier
        let initialGeneration = host.generation
        XCTAssertGreaterThan(initialPID, 0, "expected a running shell pid")

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        // `close()` otherwise releases a window this scope still owns, and the
        // runner dies on the second release after the test has finished.
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(terminalView)
        defer { window.close() }

        let sequence: [(SemanticPalette.Appearance, TerminalTheme.AppearanceVariant, Double)] = [
            (.light, .light, 4.5),
            (.dark, .dark, 4.5),
            (.highContrastLight, .highContrastLight, 7.0),
            (.highContrastDark, .highContrastDark, 7.0),
            (.light, .light, 4.5),
        ]

        for (mode, expectedVariant, floor) in sequence {
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            mode.withContrast {
                terminalView.appearance = appearance
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }

            XCTAssertEqual(
                terminalView.appliedAppearanceVariant, expectedVariant,
                "viewDidChangeEffectiveAppearance must update variant to \(expectedVariant)")

            let bg = RGBA(terminalView.nativeBackgroundColor)
            let fg = RGBA(terminalView.nativeForegroundColor)
            XCTAssertEqual(bg.a, 1.0, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(contrastRatio(fg, bg), floor)
            XCTAssertEqual(terminalView.appliedAnsiColors.count, 16)
            for (index, ansi) in terminalView.appliedAnsiColors.enumerated() {
                XCTAssertGreaterThanOrEqual(
                    contrastRatio(RGBA(ansi), bg), floor,
                    "\(mode): installed ANSI[\(index)] below \(floor):1")
            }

            XCTAssertEqual(host.processIdentifier, initialPID, "appearance flip must not restart PTY")
            XCTAssertEqual(host.generation, initialGeneration, "appearance flip must not bump generation")
            XCTAssertFalse(host.isEnded)
        }

        // Also verify app-level NSApplication.shared.appearance flips propagate
        // when the view inherits its appearance.
        let application = NSApplication.shared
        let originalAppAppearance = application.appearance
        defer { application.appearance = originalAppAppearance }
        terminalView.appearance = nil

        for (mode, expectedVariant) in [
            (SemanticPalette.Appearance.dark, TerminalTheme.AppearanceVariant.dark),
            (.light, .light),
        ] {
            let appearance = try XCTUnwrap(NSAppearance(named: mode.baseName))
            mode.withContrast {
                application.appearance = appearance
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertEqual(terminalView.appliedAppearanceVariant, expectedVariant)
            XCTAssertEqual(host.processIdentifier, initialPID)
            XCTAssertEqual(host.generation, initialGeneration)
        }
    }

    // MARK: - Font scaling & persistence

    func testTerminalFontScalingSupports60To300PercentIncluding200Percent() {
        XCTAssertEqual(TerminalTheme.fontPointSize(scale: 0.6), 8.0, accuracy: 0.01)
        XCTAssertEqual(TerminalTheme.fontPointSize(scale: 1.0), 13.5, accuracy: 0.01)
        XCTAssertEqual(TerminalTheme.fontPointSize(scale: 2.0), 27.0, accuracy: 0.01)
        XCTAssertEqual(TerminalTheme.fontPointSize(scale: 3.0), 40.5, accuracy: 0.01)

        // Clamping beyond bounds
        XCTAssertEqual(TerminalTheme.fontPointSize(scale: 0.1), 8.0, accuracy: 0.01)
        XCTAssertEqual(TerminalTheme.fontPointSize(scale: 10.0), 40.5, accuracy: 0.01)
        XCTAssertEqual(TerminalTheme.fontPointSize(scale: .nan), 13.5, accuracy: 0.01)
    }

    func testFontScalingUpTo200PercentAndResetDoesNotRestartPTY() throws {
        let session = TerminalSession.resolve(document: nil, vault: nil)
        let host = TerminalProcessHost(
            id: UUID(),
            session: session,
            generation: 0,
            onTitleChange: { _, _ in },
            onExit: { _, _ in },
            onLaunchFailure: { _, _ in })
        defer { host.end() }

        let initialPID = host.processIdentifier
        let initialGeneration = host.generation
        XCTAssertGreaterThan(initialPID, 0)

        host.syncAppearanceAndFontScale(2.0)
        XCTAssertEqual(host.view.font.pointSize, 27.0, accuracy: 0.01)
        XCTAssertEqual(host.processIdentifier, initialPID)
        XCTAssertEqual(host.generation, initialGeneration)

        host.syncAppearanceAndFontScale(0.6)
        XCTAssertEqual(host.view.font.pointSize, 8.0, accuracy: 0.01)
        XCTAssertEqual(host.processIdentifier, initialPID)
        XCTAssertEqual(host.generation, initialGeneration)

        host.syncAppearanceAndFontScale(1.0)
        XCTAssertEqual(host.view.font.pointSize, 13.5, accuracy: 0.01)
        XCTAssertEqual(host.processIdentifier, initialPID)
        XCTAssertEqual(host.generation, initialGeneration)
    }

    func testTerminalFontScalePreferencePersistsAndClamps() {
        let suite = "markdev.terminal.preferences.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(
            EditorPreferences.storedTerminalFontScale(in: defaults),
            EditorPreferences.defaultTerminalFontScale,
            accuracy: 0.001)

        defaults.set(2.0, forKey: EditorPreferences.Key.terminalFontScale)
        XCTAssertEqual(EditorPreferences.storedTerminalFontScale(in: defaults), 2.0, accuracy: 0.001)

        defaults.set(0.1, forKey: EditorPreferences.Key.terminalFontScale)
        XCTAssertEqual(
            EditorPreferences.storedTerminalFontScale(in: defaults),
            EditorPreferences.minimumTerminalFontScale,
            accuracy: 0.001)

        defaults.set(9.0, forKey: EditorPreferences.Key.terminalFontScale)
        XCTAssertEqual(
            EditorPreferences.storedTerminalFontScale(in: defaults),
            EditorPreferences.maximumTerminalFontScale,
            accuracy: 0.001)
    }
}
