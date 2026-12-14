//
//  WelcomeSheetView.swift
//  MarkDev
//
//  Liquid Glass first-run welcome sheet with vault setup and starter options.
//

import MarkDevKit
import SwiftUI

/// Keeps the welcome sheet at its comfortable desktop width without exceeding
/// the window that owns it.
enum WelcomeSheetLayout {
    static let preferredWidth: CGFloat = 540
    static let horizontalMargin: CGFloat = 32

    static func width(availableWidth: CGFloat) -> CGFloat {
        guard availableWidth.isFinite, availableWidth > 0 else { return preferredWidth }
        let bounded = max(280, availableWidth - horizontalMargin)
        return min(bounded, preferredWidth)
    }
}

/// Centered Liquid Glass welcome sheet presented once on cold first launch
/// and reopenable from `Help > Welcome to MarkDev` or the Command Palette.
struct WelcomeSheetView: View {
    let onOpenVault: () -> Void
    let onCreateStarterVault: () -> Void
    let onExploreSampleNote: () -> Void
    let onStartBlankNote: () -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: GlassTheme.Spacing.loose) {
            header
            actionList
            footnote
        }
        .padding(28)
        .containerRelativeFrame(.horizontal) { availableWidth, _ in
            WelcomeSheetLayout.width(availableWidth: availableWidth)
        }
        .glassPanel(radius: GlassTheme.Radius.large, padding: EdgeInsets())
        .shadow(color: .black.opacity(0.24), radius: 30, y: 12)
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome.sheet")
    }

    private var header: some View {
        VStack(spacing: GlassTheme.Spacing.tight) {
            MarkDevLogoView(style: .app)
                .frame(width: 48, height: 48)
                .padding(.bottom, GlassTheme.Spacing.tight)
                .accessibilityHidden(true)

            Text("Welcome to MarkDev")
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("welcome.heading")

            Text("Native Markdown writing with Live Preview, math, diagrams, and linked vaults.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private var actionList: some View {
        VStack(spacing: 0) {
            WelcomeActionRow(
                symbol: "folder",
                title: "Open Vault…",
                subtitle: "Choose an existing folder of Markdown notes to browse and link.",
                isFeatured: false,
                accessibilityLabel: "Open Vault",
                accessibilityIdentifier: "welcome.action.open-vault",
                action: onOpenVault
            )

            Divider().opacity(0.4)

            WelcomeActionRow(
                symbol: "sparkles.rectangle.stack",
                title: "Create Starter Vault…",
                subtitle: "Copy a 4-note sample vault with wikilinks, math, and Mermaid diagrams.",
                isFeatured: true,
                accessibilityLabel: "Create Starter Vault",
                accessibilityIdentifier: "welcome.action.create-starter-vault",
                action: onCreateStarterVault
            )

            Divider().opacity(0.4)

            WelcomeActionRow(
                symbol: "doc.text",
                title: "Explore Sample Note",
                subtitle: "Open an interactive Live Preview guide in memory without saving to disk.",
                isFeatured: false,
                accessibilityLabel: "Explore Sample Note",
                accessibilityIdentifier: "welcome.action.explore-sample-note",
                action: onExploreSampleNote
            )

            Divider().opacity(0.4)

            WelcomeActionRow(
                symbol: "square.and.pencil",
                title: "Start Blank Note",
                subtitle: "Jump straight into an empty document.",
                isFeatured: false,
                accessibilityLabel: "Start Blank Note",
                accessibilityIdentifier: "welcome.action.start-blank-note",
                action: onStartBlankNote
            )
        }
        .background(
            RoundedRectangle(cornerRadius: GlassTheme.Radius.medium)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.45))
        )
        .clipShape(RoundedRectangle(cornerRadius: GlassTheme.Radius.medium))
        .overlay(
            RoundedRectangle(cornerRadius: GlassTheme.Radius.medium)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
        )
    }

    private var footnote: some View {
        Text("Press Esc to start writing or reopen anytime from Help > Welcome to MarkDev.")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("welcome.footnote")
    }
}

private struct WelcomeActionRow: View {
    let symbol: String
    let title: String
    let subtitle: String
    let isFeatured: Bool
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: GlassTheme.Spacing.regular) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(isFeatured ? Color.primary.opacity(0.78) : Color.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: GlassTheme.Spacing.snug)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isFeatured ? Color.accentColor : Color.secondary.opacity(0.75))
                    .offset(x: isHovered && !reduceMotion ? 2 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, GlassTheme.Spacing.regular)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowFill)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(
                GlassTheme.motion(.easeOut(duration: 0.14), reduceMotion: reduceMotion)
            ) {
                isHovered = hovering
            }
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(subtitle)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private var rowFill: Color {
        if isFeatured {
            return Color.accentColor.opacity(isHovered ? 0.18 : 0.11)
        }
        return isHovered ? Color.primary.opacity(0.05) : .clear
    }
}
