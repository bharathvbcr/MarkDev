//
//  EditorPreferences.swift
//  MarkDevKit
//
//  Typed values and stable persistence keys for application-wide editor choices.
//

import AppKit
import Foundation

/// The single persistence contract shared by settings, every editor window,
/// Peek panels, and the Finder Quick Look extension.
public enum EditorPreferences {
    /// Info.plist key carrying the App Group this bundle's signature grants.
    public static let appGroupInfoKey = "MarkDevAppGroupIdentifier"

    /// The App Group shared by MarkDev and its Quick Look extension, or `nil`
    /// when this build was signed without one.
    ///
    /// The group is Team-ID-prefixed and exists only in identity-signed
    /// builds, so the value comes from the build (Info.plist) rather than a
    /// constant: an ad-hoc build has no team and claims no group, and opening
    /// a group suite the signature does not grant would silently use a
    /// different store in each process.
    public static var appGroupIdentifier: String? {
        appGroupIdentifier(in: .main)
    }

    /// Reads ``appGroupInfoKey`` from `bundle`, treating a missing, non-string
    /// or empty value as "no App Group".
    public static func appGroupIdentifier(in bundle: Bundle) -> String? {
        guard let value = bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String,
              !value.isEmpty else {
            return nil
        }
        return value
    }

    /// Stable user-defaults keys. Keep these strings unchanged across releases.
    public enum Key {
        public static let mode = "shell.editorMode"
        public static let themePreset = "markdev.themePreset"
        public static let appearance = "markdev.appearanceOverride"
        public static let terminalFontScale = "markdev.terminalFontScale"
        public static let fontScale = "markdev.fontScale"
        public static let useDynamicType = "markdev.useDynamicType"
        public static let appGroupMigrationComplete = "markdev.appGroupMigrationComplete"
    }

    public static let defaultMode: EditorMode = .livePreview
    public static let defaultThemePreset: ThemePreset = .standard
    public static let defaultAppearance: Appearance = .system
    public static let defaultTerminalFontScale: Double = 1.0
    public static let minimumTerminalFontScale: Double = 0.6
    public static let maximumTerminalFontScale: Double = 3.0
    public static let terminalFontScaleStep: Double = 0.1
    public static let defaultFontScale: CGFloat = 1.0
    public static let fontScaleRange: ClosedRange<CGFloat> = 0.6...3.0
    public static let fontScaleStep: CGFloat = 0.1
    public static let defaultUseDynamicType = false

    private static let migratableKeys = [
        Key.mode,
        Key.themePreset,
        Key.appearance,
        Key.fontScale,
        Key.useDynamicType,
    ]

    /// Resolves the shared App Group `UserDefaults` suite, migrating legacy
    /// `UserDefaults.standard` values once and falling back cleanly to
    /// `standard` when the build has no App Group (ad-hoc builds and unit
    /// tests) or the suite cannot be opened.
    public static func resolveSharedDefaults(
        suiteName: String? = appGroupIdentifier,
        standard: UserDefaults = .standard,
        suiteFactory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) -> UserDefaults {
        guard let suiteName, !suiteName.isEmpty, let suite = suiteFactory(suiteName) else {
            return standard
        }
        migrateIfNeeded(from: standard, to: suite)
        return suite
    }

    /// Where the typography settings take effect, for the caption beside them.
    ///
    /// Finder previews run in their own process and can read the settings only
    /// through the App Group, which an ad-hoc build does not have.
    public static func typographyScopeDescription(
        suiteName: String? = appGroupIdentifier
    ) -> String {
        guard let suiteName, !suiteName.isEmpty else {
            return "Applies to editor panes and Peek panels. Finder previews keep the standard "
                + "text settings in this build."
        }
        return "Applies identically across editor panes, Peek panels, and Finder Quick Look previews."
    }

    /// The canonical shared `UserDefaults` store for MarkDev and MarkDevQuickLook.
    public static var sharedDefaults: UserDefaults {
        resolveSharedDefaults()
    }

    /// Copies existing preference keys from `source` (`UserDefaults.standard`)
    /// into `destination` (the App Group suite) exactly once, preserving any
    /// values already set in `destination`.
    @discardableResult
    public static func migrateIfNeeded(
        from source: UserDefaults = .standard,
        to destination: UserDefaults
    ) -> Bool {
        guard source !== destination else { return false }
        guard !destination.bool(forKey: Key.appGroupMigrationComplete) else { return false }

        for key in migratableKeys {
            guard destination.object(forKey: key) == nil,
                  let legacyValue = source.object(forKey: key)
            else { continue }
            destination.set(legacyValue, forKey: key)
        }
        destination.set(true, forKey: Key.appGroupMigrationComplete)
        return true
    }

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
            fontScale: CGFloat = EditorPreferences.defaultFontScale,
            useDynamicType: Bool = EditorPreferences.defaultUseDynamicType
        ) -> EditorTheme {
            theme.resolved(
                fontScale: EditorPreferences.clampedFontScale(fontScale),
                useDynamicType: useDynamicType
            )
        }
    }

    public enum Appearance: String, CaseIterable, Identifiable, Sendable {
        case system
        case light
        case dark

        public var id: String { rawValue }

        /// The AppKit appearance this choice forces, or `nil` to follow the
        /// system.
        ///
        /// Never one of the high-contrast names. AppKit gives those back from
        /// `bestMatch(from:)` for these two while Increase Contrast is on; they
        /// are not for assigning, and its header documents
        /// `NSAppearance(named:)` as returning `nil` for them, which would turn
        /// an explicit Light or Dark into System.
        public var nsAppearanceName: NSAppearance.Name? {
            switch self {
            case .system: nil
            case .light: .aqua
            case .dark: .darkAqua
            }
        }

        // The Quick Look extension must not reference the shared application;
        // it compiles this file only for the shared preference keys and
        // typography values.
        #if !MARKDEV_QUICKLOOK
        @MainActor
        public func apply(to application: NSApplication = .shared) {
            application.appearance = nsAppearanceName.flatMap(NSAppearance.init(named:))
        }
        #endif
    }

    /// Clamps a font scale multiplier to the supported `0.6...3.0` range.
    public static func clampedFontScale(_ value: CGFloat) -> CGFloat {
        guard value.isFinite, value > 0 else { return defaultFontScale }
        return min(max(value, fontScaleRange.lowerBound), fontScaleRange.upperBound)
    }

    /// Reads the default writing mode for new panes through the same
    /// validation used by the typed UI. Unknown values fall back to
    /// ``defaultMode``.
    public static func storedMode(in defaults: UserDefaults = sharedDefaults) -> EditorMode {
        guard let rawValue = defaults.string(forKey: Key.mode) else {
            return defaultMode
        }
        return EditorMode(rawValue: rawValue) ?? defaultMode
    }

    /// Reads the stored font preset, falling back to ``defaultThemePreset`` for
    /// missing or unknown values.
    public static func storedThemePreset(
        in defaults: UserDefaults = sharedDefaults
    ) -> ThemePreset {
        guard let rawValue = defaults.string(forKey: Key.themePreset) else {
            return defaultThemePreset
        }
        return ThemePreset(rawValue: rawValue) ?? defaultThemePreset
    }

    /// Reads the stored font scale multiplier, clamped to ``fontScaleRange``.
    public static func storedFontScale(in defaults: UserDefaults = sharedDefaults) -> CGFloat {
        guard defaults.object(forKey: Key.fontScale) != nil else {
            return defaultFontScale
        }
        return clampedFontScale(CGFloat(defaults.double(forKey: Key.fontScale)))
    }

    /// Reads whether typography follows the system Dynamic Type body size.
    public static func storedUseDynamicType(in defaults: UserDefaults = sharedDefaults) -> Bool {
        guard defaults.object(forKey: Key.useDynamicType) != nil else {
            return defaultUseDynamicType
        }
        return defaults.bool(forKey: Key.useDynamicType)
    }

    /// Reads the launch value through the same validation used by the typed UI.
    /// Unknown values fall back to the system appearance instead of pinning a
    /// stale or future spelling indefinitely.
    public static func storedAppearance(
        in defaults: UserDefaults = sharedDefaults
    ) -> Appearance {
        guard let rawValue = defaults.string(forKey: Key.appearance) else {
            return defaultAppearance
        }
        return Appearance(rawValue: rawValue) ?? defaultAppearance
    }

    /// Steps a font scale by `delta` (rounded to two decimal places to avoid
    /// floating-point drift) and clamps to ``fontScaleRange``.
    public static func steppedFontScale(from current: CGFloat, delta: CGFloat) -> CGFloat {
        let base = clampedFontScale(current)
        guard delta.isFinite else { return base }
        let stepped = ((base + delta) * 100).rounded() / 100
        return min(max(stepped, fontScaleRange.lowerBound), fontScaleRange.upperBound)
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
