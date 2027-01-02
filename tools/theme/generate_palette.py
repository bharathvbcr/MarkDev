#!/usr/bin/env python3
"""Validate contracts/theme/semantic_palette.json and generate Swift & Rust token tables.

Usage:
    python3 tools/theme/generate_palette.py --generate
    python3 tools/theme/generate_palette.py --check
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_MANIFEST = REPO_ROOT / "contracts" / "theme" / "semantic_palette.json"
DEFAULT_SWIFT_OUT = REPO_ROOT / "app" / "MarkDevKit" / "Editor" / "SemanticPalette.generated.swift"
DEFAULT_RUST_OUT = (
    REPO_ROOT / "core" / "crates" / "markdev-html" / "src" / "mermaid" / "palette_generated.rs"
)

APPEARANCES = ("light", "dark", "highContrastLight", "highContrastDark")
HEX_RE = re.compile(r"^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$")

MERMAID_FIELDS = (
    ("canvas", "mermaidCanvas"),
    ("node_bg", "mermaidNodeBg"),
    ("node_stroke", "mermaidNodeStroke"),
    ("accent_stroke", "mermaidAccentStroke"),
    ("muted_stroke", "mermaidMutedStroke"),
    ("border", "mermaidBorder"),
    ("subtle", "mermaidSubtle"),
    ("text", "mermaidText"),
    ("muted", "mermaidMuted"),
    ("edge", "mermaidEdge"),
    ("edge_accent", "mermaidEdgeAccent"),
    ("note_bg", "mermaidNoteBg"),
    ("gantt_bg", "mermaidGanttBg"),
    ("gantt_done", "mermaidGanttDone"),
    ("gantt_active", "mermaidGanttActive"),
    ("gantt_crit", "mermaidGanttCrit"),
)


@dataclass(frozen=True)
class RGBA:
    r: float
    g: float
    b: float
    a: float = 1.0

    def over(self, backdrop: RGBA) -> RGBA:
        inv = 1.0 - self.a
        return RGBA(
            r=self.a * self.r + inv * backdrop.r,
            g=self.a * self.g + inv * backdrop.g,
            b=self.a * self.b + inv * backdrop.b,
            a=1.0,
        )

    def with_alpha(self, alpha: float) -> RGBA:
        return RGBA(self.r, self.g, self.b, alpha)


def parse_hex_color(value: str) -> RGBA:
    match = HEX_RE.match(value)
    if not match:
        raise ValueError(f"Invalid sRGB hex color {value!r} (expected #RRGGBB or #RRGGBBAA)")
    digits = match.group(1)
    r = int(digits[0:2], 16) / 255.0
    g = int(digits[2:4], 16) / 255.0
    b = int(digits[4:6], 16) / 255.0
    a = int(digits[6:8], 16) / 255.0 if len(digits) == 8 else 1.0
    return RGBA(r, g, b, a)


def relative_luminance(color: RGBA) -> float:
    def linearize(channel: float) -> float:
        return channel / 12.92 if channel <= 0.04045 else ((channel + 0.055) / 1.055) ** 2.4

    return (
        0.2126 * linearize(color.r)
        + 0.7152 * linearize(color.g)
        + 0.0722 * linearize(color.b)
    )


def contrast_ratio(fg: RGBA, bg: RGBA) -> float:
    l1 = relative_luminance(fg)
    l2 = relative_luminance(bg)
    lighter = max(l1, l2)
    darker = min(l1, l2)
    return (lighter + 0.05) / (darker + 0.05)


def resolve_layer(spec: str, tokens: dict[str, str], manifest: dict[str, Any]) -> RGBA:
    if "@" in spec:
        token_name, alpha_spec = spec.split("@", 1)
        color = parse_hex_color(tokens[token_name])
        if alpha_spec in manifest and isinstance(manifest[alpha_spec], (int, float)):
            alpha = float(manifest[alpha_spec])
        else:
            alpha = float(alpha_spec)
        return color.with_alpha(alpha)
    return parse_hex_color(tokens[spec])


def composite_stack(specs: list[str], tokens: dict[str, str], manifest: dict[str, Any]) -> RGBA:
    if not specs:
        raise ValueError("Background layer stack must not be empty")
    current = resolve_layer(specs[0], tokens, manifest)
    if current.a < 1.0:
        raise ValueError(f"Base layer {specs[0]!r} must be opaque (alpha == 1.0)")
    for spec in specs[1:]:
        current = resolve_layer(spec, tokens, manifest).over(current)
    return current


def validate_manifest(manifest: dict[str, Any]) -> list[str]:
    errors: list[str] = []

    if manifest.get("schema_version") != 1:
        errors.append(f"Unsupported schema_version: {manifest.get('schema_version')!r}")

    appearances = manifest.get("appearances")
    if not isinstance(appearances, dict):
        return ["Manifest missing 'appearances' object"]

    missing_appearances = [name for name in APPEARANCES if name not in appearances]
    if missing_appearances:
        return [f"Manifest missing required appearances: {missing_appearances}"]

    reference_keys = set(appearances[APPEARANCES[0]].keys())
    for name in APPEARANCES:
        tokens = appearances[name]
        if not isinstance(tokens, dict):
            errors.append(f"Appearance {name!r} must be an object")
            continue
        keys = set(tokens.keys())
        if keys != reference_keys:
            extra = sorted(keys - reference_keys)
            missing = sorted(reference_keys - keys)
            errors.append(
                f"Appearance {name!r} token keys mismatch (missing={missing}, extra={extra})"
            )
        for token_name, raw in tokens.items():
            if not isinstance(raw, str):
                errors.append(f"{name}.{token_name}: color must be a hex string")
                continue
            try:
                rgba = parse_hex_color(raw)
            except ValueError as exc:
                errors.append(f"{name}.{token_name}: {exc}")
                continue
            if token_name.startswith("mermaid") and rgba.a < 1.0:
                errors.append(
                    f"{name}.{token_name}: Mermaid SVG token must be opaque #RRGGBB, got {raw!r}"
                )

    for _, manifest_key in MERMAID_FIELDS:
        if manifest_key not in reference_keys:
            errors.append(f"Manifest missing required Mermaid token {manifest_key!r}")

    assertions = manifest.get("contrast_assertions")
    if not isinstance(assertions, list) or not assertions:
        errors.append("Manifest must declare non-empty 'contrast_assertions'")
        return errors

    for assertion in assertions:
        assertion_id = assertion.get("id", "<unnamed>")
        fg_spec = assertion.get("fg")
        bg_stack = assertion.get("bg")
        min_ratio = float(assertion.get("min_ratio", 0.0))
        criterion = assertion.get("criterion", "WCAG 2.2")
        if not isinstance(fg_spec, str) or not isinstance(bg_stack, list) or not bg_stack:
            errors.append(f"Assertion {assertion_id!r} has invalid fg/bg specification")
            continue
        # A mark drawn in some appearances only (the dark highlight outline) is
        # checked in those; naming none, or an unknown one, is an error.
        scope = assertion.get("appearances", list(APPEARANCES))
        if (
            not isinstance(scope, list)
            or not scope
            or any(name not in APPEARANCES for name in scope)
        ):
            errors.append(f"Assertion {assertion_id!r} has invalid appearances {scope!r}")
            continue
        for appearance in scope:
            tokens = appearances[appearance]
            try:
                bg = composite_stack(bg_stack, tokens, manifest)
                fg = resolve_layer(fg_spec, tokens, manifest).over(bg)
                ratio = contrast_ratio(fg, bg)
            except Exception as exc:  # noqa: BLE001
                errors.append(f"[{appearance}] {assertion_id}: failed to evaluate ({exc})")
                continue
            if ratio < min_ratio:
                errors.append(
                    f"[{appearance}] {assertion_id} ({criterion}): "
                    f"{fg_spec} on {' + '.join(bg_stack)} = {ratio:.2f}:1 < {min_ratio:.1f}:1"
                )

    return errors


def _swift_rgba_expr(hex_str: str) -> str:
    c = parse_hex_color(hex_str)
    return f"RGBA(r: {c.r:.6f}, g: {c.g:.6f}, b: {c.b:.6f}, a: {c.a:.6f})"


def render_swift(manifest: dict[str, Any]) -> str:
    appearances = manifest["appearances"]
    callout_fill_alpha = float(manifest.get("callout_fill_alpha", 0.12))
    status_fill_alpha = float(manifest.get("status_fill_alpha", 0.14))
    swift_tokens = [k for k in appearances["light"].keys() if not k.startswith("mermaid")]

    lines: list[str] = [
        "//",
        "//  SemanticPalette.generated.swift",
        "//  MarkDevKit",
        "//",
        "//  GENERATED FILE — DO NOT EDIT DIRECTLY.",
        "//  Source: contracts/theme/semantic_palette.json",
        "//  Generator: python3 tools/theme/generate_palette.py --generate",
        "//",
        "",
        "import AppKit",
        "",
        "/// Cross-layer semantic color tokens generated from `contracts/theme/semantic_palette.json`.",
        "///",
        "/// Zero runtime disk I/O: all four macOS appearances (`light`, `dark`,",
        "/// `highContrastLight`, `highContrastDark`) are compiled directly into static",
        "/// sRGB tables and resolved dynamically against the active `NSAppearance`.",
        "public enum SemanticPalette {",
        "    /// Four-state appearance matching macOS Light, Dark, and Increase Contrast modes.",
        "    public enum Appearance: UInt8, CaseIterable, Sendable {",
        "        case light = 0",
        "        case dark = 1",
        "        case highContrastLight = 2",
        "        case highContrastDark = 3",
        "",
        "        public init(dark: Bool, highContrast: Bool) {",
        "            switch (dark, highContrast) {",
        "            case (false, false): self = .light",
        "            case (true, false): self = .dark",
        "            case (false, true): self = .highContrastLight",
        "            case (true, true): self = .highContrastDark",
        "            }",
        "        }",
        "",
        "        /// Stands in for macOS Increase Contrast while set, for tests.",
        "        ///",
        "        /// AppKit offers no way to make a high-contrast appearance: the",
        "        /// high-contrast names are only for `bestMatch(from:)`, which returns",
        "        /// them for `.aqua` and `.darkAqua` while the user has the setting on.",
        "        @TaskLocal static var increaseContrastOverride: Bool?",
        "",
        "        public init(nsAppearance: NSAppearance) {",
        "            let matched = Self(match: nsAppearance.bestMatch(from: Self.matchCandidates))",
        "            self.init(",
        "                dark: matched.isDark,",
        "                highContrast: Self.increaseContrastOverride ?? matched.isHighContrast)",
        "        }",
        "",
        "        /// What to ask `bestMatch(from:)` for: leave the high-contrast names out",
        "        /// and AppKit can only answer with the standard ones.",
        "        static var matchCandidates: [NSAppearance.Name] {",
        "            [",
        "                .accessibilityHighContrastAqua,",
        "                .accessibilityHighContrastDarkAqua,",
        "                .aqua,",
        "                .darkAqua,",
        "            ]",
        "        }",
        "",
        "        /// Reads AppKit's answer to ``matchCandidates``.",
        "        init(match: NSAppearance.Name?) {",
        "            switch match {",
        "            case .accessibilityHighContrastAqua:",
        "                self = .highContrastLight",
        "            case .accessibilityHighContrastDarkAqua:",
        "                self = .highContrastDark",
        "            case .darkAqua:",
        "                self = .dark",
        "            default:",
        "                self = .light",
        "            }",
        "        }",
        "",
        "        public var isDark: Bool {",
        "            self == .dark || self == .highContrastDark",
        "        }",
        "",
        "        public var isHighContrast: Bool {",
        "            self == .highContrastLight || self == .highContrastDark",
        "        }",
        "    }",
        "",
        "    /// Concrete sRGB components for one token in one appearance.",
        "    public struct RGBA: Sendable, Equatable {",
        "        public let r: CGFloat",
        "        public let g: CGFloat",
        "        public let b: CGFloat",
        "        public let a: CGFloat",
        "",
        "        public var nsColor: NSColor {",
        "            NSColor(srgbRed: r, green: g, blue: b, alpha: a)",
        "        }",
        "    }",
        "",
        "    /// Quad of sRGB values across all four appearances.",
        "    public struct Token: Sendable, Equatable {",
        "        public let name: String",
        "        public let light: RGBA",
        "        public let dark: RGBA",
        "        public let highContrastLight: RGBA",
        "        public let highContrastDark: RGBA",
        "",
        "        public func rgba(for appearance: Appearance) -> RGBA {",
        "            switch appearance {",
        "            case .light: light",
        "            case .dark: dark",
        "            case .highContrastLight: highContrastLight",
        "            case .highContrastDark: highContrastDark",
        "            }",
        "        }",
        "",
        "        public func color(for appearance: Appearance) -> NSColor {",
        "            rgba(for: appearance).nsColor",
        "        }",
        "",
        "        public var dynamicColor: NSColor {",
        "            let token = self",
        r'            return NSColor(name: NSColor.Name("MarkDev.\(name)")) { appearance in',
        "                token.color(for: Appearance(nsAppearance: appearance))",
        "            }",
        "        }",
        "    }",
        "",
        f"    public static let calloutFillAlpha: CGFloat = {callout_fill_alpha:.6f}",
        f"    public static let statusFillAlpha: CGFloat = {status_fill_alpha:.6f}",
        "",
        "    public enum Tokens {",
    ]

    for token in swift_tokens:
        l_expr = _swift_rgba_expr(appearances["light"][token])
        d_expr = _swift_rgba_expr(appearances["dark"][token])
        hcl_expr = _swift_rgba_expr(appearances["highContrastLight"][token])
        hcd_expr = _swift_rgba_expr(appearances["highContrastDark"][token])
        lines.extend(
            [
                f"        public static let {token} = Token(",
                f'            name: "{token}",',
                f"            light: {l_expr},",
                f"            dark: {d_expr},",
                f"            highContrastLight: {hcl_expr},",
                f"            highContrastDark: {hcd_expr}",
                "        )",
            ]
        )

    lines.append("    }")
    lines.append("")

    for token in swift_tokens:
        lines.append(f"    public static let {token}: NSColor = Tokens.{token}.dynamicColor")

    lines.extend(
        [
            "",
            "    /// Computes WCAG 2.2 relative luminance for a resolved sRGB color.",
            "    public static func relativeLuminance(of color: NSColor) -> Double {",
            "        guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }",
            "        func linear(_ c: CGFloat) -> Double {",
            "            let v = Double(min(max(c, 0), 1))",
            "            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)",
            "        }",
            "        return 0.2126 * linear(srgb.redComponent)",
            "            + 0.7152 * linear(srgb.greenComponent)",
            "            + 0.0722 * linear(srgb.blueComponent)",
            "    }",
            "",
            "    /// Picks whichever checkmark ink (light or dark) yields higher WCAG 2.2",
            "    /// contrast against `accent` resolved in the active appearance.",
            "    public static func checkmarkColor(for accent: NSColor) -> NSColor {",
            "        NSColor(name: NSColor.Name(\"MarkDev.checkmarkAdaptive\")) { appearance in",
            "            let mode = Appearance(nsAppearance: appearance)",
            "            let lightInk = Tokens.checkmarkLightInk.color(for: mode)",
            "            let darkInk = Tokens.checkmarkDarkInk.color(for: mode)",
            "            var resolvedAccent = accent",
            "            appearance.performAsCurrentDrawingAppearance {",
            "                if let srgb = accent.usingColorSpace(.sRGB) {",
            "                    resolvedAccent = srgb",
            "                }",
            "            }",
            "            let accentLum = relativeLuminance(of: resolvedAccent)",
            "            let lightLum = relativeLuminance(of: lightInk)",
            "            let darkLum = relativeLuminance(of: darkInk)",
            "            let lightRatio = (max(lightLum, accentLum) + 0.05) / (min(lightLum, accentLum) + 0.05)",
            "            let darkRatio = (max(darkLum, accentLum) + 0.05) / (min(darkLum, accentLum) + 0.05)",
            "            return lightRatio >= darkRatio ? lightInk : darkInk",
            "        }",
            "    }",
            "}",
            "",
        ]
    )

    return "\n".join(lines)


def render_rust(manifest: dict[str, Any]) -> str:
    appearances = manifest["appearances"]

    def palette_const(const_name: str, appearance_key: str) -> list[str]:
        tokens = appearances[appearance_key]
        out = [f"pub(crate) const {const_name}: StandalonePalette = StandalonePalette {{"]
        for field_name, manifest_key in MERMAID_FIELDS:
            out.append(f'    {field_name}: "{tokens[manifest_key]}",')
        out.append("};")
        return out

    lines: list[str] = [
        "// GENERATED FILE — DO NOT EDIT DIRECTLY.",
        "// Source: contracts/theme/semantic_palette.json",
        "// Generator: python3 tools/theme/generate_palette.py --generate",
        "",
        "/// Standalone Mermaid SVG color palette generated from the shared semantic manifest.",
        "#[derive(Debug, Clone, Copy, PartialEq, Eq)]",
        "pub(crate) struct StandalonePalette {",
    ]
    for field_name, _ in MERMAID_FIELDS:
        lines.append(f"    pub {field_name}: &'static str,")
    lines.extend(["}", ""])

    lines.extend(palette_const("LIGHT", "light"))
    lines.append("")
    lines.extend(palette_const("DARK", "dark"))
    lines.append("")
    lines.extend(palette_const("HIGH_CONTRAST_LIGHT", "highContrastLight"))
    lines.append("")
    lines.extend(palette_const("HIGH_CONTRAST_DARK", "highContrastDark"))
    lines.append("")

    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--swift-out", type=Path, default=DEFAULT_SWIFT_OUT)
    parser.add_argument("--rust-out", type=Path, default=DEFAULT_RUST_OUT)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--check",
        action="store_true",
        help="Validate WCAG 2.2 contrast assertions and verify generated files match the manifest.",
    )
    mode.add_argument(
        "--generate",
        action="store_true",
        help="Validate contrast assertions and write generated Swift and Rust palette files.",
    )
    args = parser.parse_args(argv)

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    errors = validate_manifest(manifest)
    if errors:
        print(
            f"Semantic palette validation failed ({len(errors)} error(s)):",
            file=sys.stderr,
        )
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    swift_content = render_swift(manifest)
    rust_content = render_rust(manifest)

    assertion_count = sum(
        len(assertion.get("appearances", APPEARANCES))
        for assertion in manifest["contrast_assertions"]
    )

    if args.check:
        drift: list[str] = []
        for path, expected in ((args.swift_out, swift_content), (args.rust_out, rust_content)):
            if not path.is_file():
                drift.append(f"Missing generated file: {path}")
            elif path.read_text(encoding="utf-8") != expected:
                drift.append(f"Generated file out of date: {path}")
        if drift:
            print(
                "Generated palette files are out of sync with contracts/theme/semantic_palette.json:",
                file=sys.stderr,
            )
            for item in drift:
                print(f"  - {item}", file=sys.stderr)
            print(
                "Run `python3 tools/theme/generate_palette.py --generate` to update them.",
                file=sys.stderr,
            )
            return 1
        print(
            f"Semantic palette OK: {assertion_count} WCAG 2.2 contrast checks passed "
            f"across {len(APPEARANCES)} appearances; Swift and Rust outputs are up to date."
        )
        return 0

    args.swift_out.parent.mkdir(parents=True, exist_ok=True)
    args.rust_out.parent.mkdir(parents=True, exist_ok=True)
    args.swift_out.write_text(swift_content, encoding="utf-8")
    args.rust_out.write_text(rust_content, encoding="utf-8")
    print(
        f"Generated {args.swift_out} and {args.rust_out} "
        f"({assertion_count} WCAG 2.2 contrast checks passed)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
