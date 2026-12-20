//
//  EditorPreferences.swift
//  MarkDevKit
//
//  Typed values and stable persistence keys for application-wide editor choices.
//

import AppKit
import Foundation

/// The single persistence contract shared by settings and every editor window.
public enum EditorPreferences {
    /// Stable user-defaults keys. Keep these strings unchanged across releases.
    public enum Key {
        public static let mode = "shell.editorMode"
        public static let themePreset = "markdev.themePreset"
        public static let appearance = "markdev.appearanceOverride"
        public static let terminalFontScale = "markdev.terminalFontScale"
    }

    public static let defaultMode: EditorMode = .livePreview
    public static let defaultThemePreset: ThemePreset = .standard
    public static let defaultAppearance: Appearance = .system
    public static let defaultTerminalFontScale: Double = 1.0
    public static let minimumTerminalFontScale: Double = 0.6
    public static let maximumTerminalFontScale: Double = 3.0
    public static let terminalFontScaleStep: Double = 0.1

    public enum ThemePreset: String, CaseIterable, Identifiable, Sendable {
        case standard
        case serif
        case mono

        public var id: String { rawValue }

        @MainActor
        public var theme: EditorTheme {
            switch self {
            case .standard: .standard
            case .serif: .serif
            case .mono: .mono
            }
        }
    }

    public enum Appearance: String, CaseIterable, Identifiable, Sendable {
        case system
        case light
        case dark

        public var id: String { rawValue }

        /// Resolves the AppKit appearance name while preserving macOS Increase
        /// Contrast when `highContrast` is enabled.
        public func nsAppearanceName(highContrast: Bool) -> NSAppearance.Name? {
            switch self {
            case .system: nil
            case .light: highContrast ? .accessibilityHighContrastAqua : .aqua
            case .dark: highContrast ? .accessibilityHighContrastDarkAqua : .darkAqua
            }
        }

        public var nsAppearanceName: NSAppearance.Name? {
            nsAppearanceName(
                highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        }

        @MainActor
        public func apply(
            to application: NSApplication = .shared,
            highContrast: Bool = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        ) {
            application.appearance = nsAppearanceName(highContrast: highContrast)
                .flatMap(NSAppearance.init(named:))
        }
    }

    /// Reads the default writing mode for new panes through the same
    /// validation used by the typed UI. Unknown values fall back to
    /// ``defaultMode``.
    public static func storedMode(in defaults: UserDefaults = .standard) -> EditorMode {
        guard let rawValue = defaults.string(forKey: Key.mode) else {
            return defaultMode
        }
        return EditorMode(rawValue: rawValue) ?? defaultMode
    }

    /// Reads the launch value through the same validation used by the typed UI.
    /// Unknown values fail back to the system appearance instead of pinning a
    /// stale or future spelling indefinitely.
    public static func storedAppearance(in defaults: UserDefaults = .standard) -> Appearance {
        guard let rawValue = defaults.string(forKey: Key.appearance) else {
            return defaultAppearance
        }
        return Appearance(rawValue: rawValue) ?? defaultAppearance
    }

    /// Clamps a persisted or interactive terminal font scale to `[0.6, 3.0]`.
    public static func clampedTerminalFontScale(_ scale: Double) -> Double {
        guard scale.isFinite else { return defaultTerminalFontScale }
        return min(max(scale, minimumTerminalFontScale), maximumTerminalFontScale)
    }

    /// Reads the persisted terminal font scale, falling back to `1.0` when
    /// absent or invalid and clamping out-of-range values to `[0.6, 3.0]`.
    public static func storedTerminalFontScale(in defaults: UserDefaults = .standard) -> Double {
        guard defaults.object(forKey: Key.terminalFontScale) != nil else {
            return defaultTerminalFontScale
        }
        return clampedTerminalFontScale(defaults.double(forKey: Key.terminalFontScale))
    }
}
