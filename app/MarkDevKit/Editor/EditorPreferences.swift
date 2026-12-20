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
        public static let fontScale = "markdev.fontScale"
        public static let useDynamicType = "markdev.useDynamicType"
    }

    public static let defaultMode: EditorMode = .livePreview
    public static let defaultThemePreset: ThemePreset = .standard
    public static let defaultAppearance: Appearance = .system
    public static let defaultFontScale: Double = 1.0
    public static let fontScaleRange: ClosedRange<Double> = 0.6...3.0
    public static let fontScaleStep: Double = 0.1
    public static let defaultUseDynamicType: Bool = true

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

        @MainActor
        public func resolvedTheme(
            fontScale: Double = EditorPreferences.defaultFontScale,
            useDynamicType: Bool = EditorPreferences.defaultUseDynamicType
        ) -> EditorTheme {
            theme.resolved(
                fontScale: CGFloat(EditorPreferences.clampedFontScale(fontScale)),
                useDynamicType: useDynamicType
            )
        }
    }

    public enum Appearance: String, CaseIterable, Identifiable, Sendable {
        case system
        case light
        case dark

        public var id: String { rawValue }

        public var nsAppearanceName: NSAppearance.Name? {
            switch self {
            case .system: nil
            case .light: .aqua
            case .dark: .darkAqua
            }
        }

        @MainActor
        public func apply(to application: NSApplication = .shared) {
            application.appearance = nsAppearanceName.flatMap(NSAppearance.init(named:))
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

    /// Clamps a font scale to `fontScaleRange` (`0.6...3.0`), falling back to
    /// ``defaultFontScale`` for non-finite values.
    public static func clampedFontScale(_ value: Double) -> Double {
        guard value.isFinite else { return defaultFontScale }
        return min(max(value, fontScaleRange.lowerBound), fontScaleRange.upperBound)
    }

    /// Steps a font scale by `delta` (rounded to two decimal places to avoid
    /// floating-point drift) and clamps to ``fontScaleRange``.
    public static func steppedFontScale(from current: Double, delta: Double) -> Double {
        let base = clampedFontScale(current)
        guard delta.isFinite else { return base }
        let stepped = ((base + delta) * 100).rounded() / 100
        return clampedFontScale(stepped)
    }

    /// Reads the persisted font scale through the same clamping used by the UI.
    /// Missing or invalid values fall back to ``defaultFontScale``.
    public static func storedFontScale(in defaults: UserDefaults = .standard) -> Double {
        guard let raw = defaults.object(forKey: Key.fontScale) else {
            return defaultFontScale
        }
        if raw is Bool {
            return defaultFontScale
        }
        if let value = raw as? Double {
            return clampedFontScale(value)
        }
        return defaultFontScale
    }

    /// Reads whether editor and preview surfaces should follow macOS Dynamic Type.
    /// Missing or invalid values fall back to ``defaultUseDynamicType`` (`true`).
    public static func storedUseDynamicType(in defaults: UserDefaults = .standard) -> Bool {
        guard let value = defaults.object(forKey: Key.useDynamicType) as? Bool else {
            return defaultUseDynamicType
        }
        return value
    }
}
