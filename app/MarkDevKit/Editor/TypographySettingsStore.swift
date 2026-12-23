//
//  TypographySettingsStore.swift
//  MarkDevKit
//
//  Observable single source of truth for typography preferences across
//  editor panes, Peek panels, Settings, and Finder Quick Look.
//

import AppKit
import Foundation
import Observation

/// Observable typography store backed by the shared App Group `UserDefaults`.
///
/// Combines ``EditorPreferences/ThemePreset``, ``fontScale`` (`0.6...3.0`),
/// and ``useDynamicType`` (`NSFont.preferredFont(forTextStyle: .body)`) into
/// one resolved ``EditorTheme`` so editor windows, ``PeekPanel``, and
/// `MarkDevQuickLook` never drift.
@MainActor
@Observable
public final class TypographySettingsStore {
    /// Application-wide shared instance backed by ``EditorPreferences/sharedDefaults``.
    public static let shared = TypographySettingsStore()

    private let defaults: UserDefaults
    private var isReloadingFromDefaults = false

    // Registered on the main actor and removed on deallocation regardless of
    // which thread drops the final reference.
    private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?

    /// Selected font family preset.
    public var themePreset: EditorPreferences.ThemePreset {
        didSet {
            guard !isReloadingFromDefaults, themePreset != oldValue else { return }
            defaults.set(themePreset.rawValue, forKey: EditorPreferences.Key.themePreset)
        }
    }

    /// User zoom multiplier, clamped to `0.6...3.0` (60%–300%).
    public var fontScale: CGFloat {
        didSet {
            let clamped = EditorPreferences.clampedFontScale(fontScale)
            if clamped != fontScale {
                fontScale = clamped
                return
            }
            guard !isReloadingFromDefaults, abs(fontScale - oldValue) > 0.0001 else { return }
            defaults.set(Double(fontScale), forKey: EditorPreferences.Key.fontScale)
        }
    }

    /// Whether base typography tracks macOS Dynamic Type (`NSFont.preferredFont(forTextStyle: .body)`).
    public var useDynamicType: Bool {
        didSet {
            guard !isReloadingFromDefaults, useDynamicType != oldValue else { return }
            defaults.set(useDynamicType, forKey: EditorPreferences.Key.useDynamicType)
        }
    }

    public init(defaults: UserDefaults = EditorPreferences.sharedDefaults) {
        self.defaults = defaults
        self.themePreset = EditorPreferences.storedThemePreset(in: defaults)
        self.fontScale = EditorPreferences.storedFontScale(in: defaults)
        self.useDynamicType = EditorPreferences.storedUseDynamicType(in: defaults)

        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadFromDefaults()
            }
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    /// The resolved ``EditorTheme`` combining preset, Dynamic Type, and font scale.
    public var resolvedTheme: EditorTheme {
        resolvedTheme(dynamicBodyPointSize: nil)
    }

    /// Resolves the current typography settings with an optional injected
    /// Dynamic Type body point size for deterministic testing.
    public func resolvedTheme(dynamicBodyPointSize: CGFloat? = nil) -> EditorTheme {
        EditorTheme.resolved(
            preset: themePreset,
            fontScale: fontScale,
            useDynamicType: useDynamicType,
            dynamicBodyPointSize: dynamicBodyPointSize)
    }

    /// Zooms in by 10%, clamped to `3.0` (300%).
    public func zoomIn() {
        let next = ((fontScale + 0.1) * 100).rounded() / 100
        fontScale = EditorPreferences.clampedFontScale(next)
    }

    /// Zooms out by 10%, clamped to `0.6` (60%).
    public func zoomOut() {
        let next = ((fontScale - 0.1) * 100).rounded() / 100
        fontScale = EditorPreferences.clampedFontScale(next)
    }

    /// Resets font scale to 100%.
    public func resetZoom() {
        fontScale = EditorPreferences.defaultFontScale
    }

    /// Re-reads typography values from `defaults` without writing back.
    public func reloadFromDefaults() {
        isReloadingFromDefaults = true
        defer { isReloadingFromDefaults = false }

        let nextPreset = EditorPreferences.storedThemePreset(in: defaults)
        if themePreset != nextPreset {
            themePreset = nextPreset
        }

        let nextScale = EditorPreferences.storedFontScale(in: defaults)
        if abs(fontScale - nextScale) > 0.0001 {
            fontScale = nextScale
        }

        let nextDynamicType = EditorPreferences.storedUseDynamicType(in: defaults)
        if useDynamicType != nextDynamicType {
            useDynamicType = nextDynamicType
        }
    }

    /// Lightweight one-shot theme resolution directly from cached `UserDefaults`
    /// values without registering observers or performing extra disk I/O.
    public static func resolvedThemeFromDefaults(
        _ defaults: UserDefaults = EditorPreferences.sharedDefaults,
        dynamicBodyPointSize: CGFloat? = nil
    ) -> EditorTheme {
        EditorTheme.resolved(
            preset: EditorPreferences.storedThemePreset(in: defaults),
            fontScale: EditorPreferences.storedFontScale(in: defaults),
            useDynamicType: EditorPreferences.storedUseDynamicType(in: defaults),
            dynamicBodyPointSize: dynamicBodyPointSize)
    }
}
