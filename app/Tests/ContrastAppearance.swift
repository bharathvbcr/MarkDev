//
//  ContrastAppearance.swift
//  MarkDevKitTests
//

import AppKit

@testable import MarkDevKit

/// The four palettes, reached the way a reader reaches them: Light or Dark,
/// with Increase Contrast on or off.
///
/// `NSAppearance(named: .accessibilityHighContrastAqua)` is not a way in. The
/// name is for `bestMatch(from:)` only, and what AppKit hands back for it is
/// plain Aqua wherever the setting is off, so a test written that way checks
/// Light twice. Setting the contrast here also keeps the standard palettes
/// standard on a Mac that has the setting on.
@MainActor
extension SemanticPalette.Appearance {
    /// The appearance a view is assigned to get this palette.
    var baseName: NSAppearance.Name { isDark ? .darkAqua : .aqua }

    func withContrast<R>(_ body: () throws -> R) rethrows -> R {
        try Self.$increaseContrastOverride.withValue(isHighContrast, operation: body)
    }

    static func forEach(_ body: (Self) throws -> Void) rethrows {
        for mode in allCases {
            try mode.withContrast { try body(mode) }
        }
    }

    static func forEachAsync(_ body: @MainActor (Self) async throws -> Void) async rethrows {
        for mode in allCases {
            try await $increaseContrastOverride.withValue(mode.isHighContrast) {
                try await body(mode)
            }
        }
    }
}
