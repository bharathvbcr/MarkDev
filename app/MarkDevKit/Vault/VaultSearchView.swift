//
//  VaultSearchView.swift
//  MarkDevKit
//
//  Sidebar full-text vault search and cross-file replace.
//

import SwiftUI

/// Which mode the leading sidebar is displaying.
public enum SidebarTab: String, CaseIterable, Sendable {
    case files = "Files"
    case search = "Search"

    public var symbol: String {
        switch self {
        case .files: "folder"
        case .search: "magnifyingglass"
        }
    }
}

/// Parsed representation of the secondary "Path or #tag" filter field.
public struct VaultSearchFilter: Equatable, Sendable {
    public let pathPrefix: String?
    public let tag: String?

    public init(pathPrefix: String?, tag: String?) {
        self.pathPrefix = pathPrefix
        self.tag = tag
    }

    /// Splits a compact filter string such as `architecture/ #docs` into
    /// separate path-prefix and tag filters.
    public static func parse(_ raw: String) -> VaultSearchFilter {
        var pathParts: [String] = []
        var tag: String?

        for token in raw.split(whereSeparator: \.isWhitespace) {
            let word = String(token)
            if word.hasPrefix("#") {
                let candidate = String(word.dropFirst())
                if !candidate.isEmpty, tag == nil {
                    tag = candidate
                }
            } else if !word.isEmpty {
                pathParts.append(word)
            }
        }

        let pathPrefix = pathParts.isEmpty ? nil : pathParts.joined(separator: " ")
        return VaultSearchFilter(pathPrefix: pathPrefix, tag: tag)
    }
}

/// Why Replace All cannot be offered for a preview.
public enum VaultReplacePlanError: Error, Equatable, Sendable {
    /// The preview stopped at its cap, so some matches were never shown and
    /// their true number is unknown. Replacing them would rewrite text the
    /// reader never saw.
    case previewTruncated
    /// Every shown match is excluded.
    case nothingToReplace
}

/// Summary of the exact scope about to be rewritten by Replace All.
public struct VaultReplacePlan: Equatable, Sendable {
    public let request: VaultReplaceRequest
    /// Matches to be replaced, per vault-relative path.
    public let matchCounts: [String: Int]

    public var affectedPaths: [String] { matchCounts.keys.sorted() }
    public var matchCount: Int { matchCounts.values.reduce(0, +) }

    public init(request: VaultReplaceRequest, matchCounts: [String: Int]) {
        self.request = request
        self.matchCounts = matchCounts
    }

    /// The plan for exactly what `response` showed, minus the reader's
    /// exclusions. Only files in the preview are named, each with the
    /// fingerprint of the text it was searched in.
    public static func make(
        response: VaultSearchResponse,
        query: VaultSearchQuery,
        replacement: String,
        excludedPaths: Set<String>,
        excludedOffsets: [String: Set<UInt32>]
    ) throws -> VaultReplacePlan {
        guard !response.truncated else { throw VaultReplacePlanError.previewTruncated }
        var counts: [String: Int] = [:]
        var fingerprints: [String: String] = [:]
        var excludedByPath: [String: [UInt32]] = [:]
        for group in response.files where !excludedPaths.contains(group.path) {
            let skipped = excludedOffsets[group.path] ?? []
            let excluded = group.matches.map(\.offset).filter { skipped.contains($0) }
            let count = group.matches.count - excluded.count
            guard count > 0 else { continue }
            counts[group.path] = count
            fingerprints[group.path] = group.fingerprint
            if !excluded.isEmpty { excludedByPath[group.path] = excluded }
        }
        guard !counts.isEmpty else { throw VaultReplacePlanError.nothingToReplace }
        let request = VaultReplaceRequest(
            query: query,
            replacement: replacement,
            excludedPaths: excludedPaths.sorted(),
            excludedOffsets: excludedByPath,
            expectedFingerprints: fingerprints)
        return VaultReplacePlan(request: request, matchCounts: counts)
    }

    /// This plan with `paths` left out — open notes holding unsaved edits,
    /// whose files Replace must not write under the reader.
    public func skipping(_ paths: Set<String>) -> VaultReplacePlan {
        let skipped = paths.intersection(matchCounts.keys)
        guard !skipped.isEmpty else { return self }
        var narrowed = request
        narrowed.excludedPaths = Set(narrowed.excludedPaths).union(skipped).sorted()
        for path in skipped {
            narrowed.expectedFingerprints.removeValue(forKey: path)
            narrowed.excludedOffsets.removeValue(forKey: path)
        }
        return VaultReplacePlan(
            request: narrowed,
            matchCounts: matchCounts.filter { !skipped.contains($0.key) })
    }
}

private struct VaultSearchTaskRequest: Equatable, Sendable {
    let query: VaultSearchQuery
    let contentRevision: UInt64
    let hasVault: Bool
}

/// Leading sidebar Vault Search & Replace panel.
public struct VaultSearchView: View {
    public let vault: VaultIndex
    public let hasVault: Bool
    public let isBusy: Bool
    public let statusBanner: String?
    @Binding public var query: String
    @Binding public var isReplaceExpanded: Bool
    public let focusTrigger: Int
    public let onOpenMatch: (String, UInt32) -> Void
    public let onReplaceAll: (VaultReplacePlan) -> Void
    public let onChooseVault: () -> Void

    @State private var replacement = ""
    @State private var filterText = ""
    @State private var caseSensitive = false
    @State private var wholeWord = false
    @State private var useRegex = false
    @State private var response: VaultSearchResponse = .empty
    @State private var isSearching = false
    @State private var collapsedPaths: Set<String> = []
    @State private var excludedPaths: Set<String> = []
    @State private var excludedMatchKeys: Set<String> = []
    @State private var selectedMatchKey: String?

    @FocusState private var isQueryFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        vault: VaultIndex,
        hasVault: Bool,
        isBusy: Bool = false,
        statusBanner: String? = nil,
        query: Binding<String>,
        isReplaceExpanded: Binding<Bool>,
        focusTrigger: Int = 0,
        onOpenMatch: @escaping (String, UInt32) -> Void,
        onReplaceAll: @escaping (VaultReplacePlan) -> Void,
        onChooseVault: @escaping () -> Void
    ) {
        self.vault = vault
        self.hasVault = hasVault
        self.isBusy = isBusy
        self.statusBanner = statusBanner
        self._query = query
        self._isReplaceExpanded = isReplaceExpanded
        self.focusTrigger = focusTrigger
        self.onOpenMatch = onOpenMatch
        self.onReplaceAll = onReplaceAll
        self.onChooseVault = onChooseVault
    }

    private var activeQuery: VaultSearchQuery {
        let parsedFilter = VaultSearchFilter.parse(filterText)
        return VaultSearchQuery(
            query: query,
            caseSensitive: caseSensitive,
            wholeWord: wholeWord,
            regex: useRegex,
            pathPrefix: parsedFilter.pathPrefix,
            tag: parsedFilter.tag,
            replaceWith: isReplaceExpanded ? replacement : nil,
            limit: 1_000)
    }

    private var taskRequest: VaultSearchTaskRequest {
        VaultSearchTaskRequest(
            query: activeQuery,
            contentRevision: vault.contentRevision,
            hasVault: hasVault)
    }

    private var includedStats: (files: Int, matches: Int, paths: [String]) {
        var fileCount = 0
        var matchCount = 0
        var paths: [String] = []
        for group in response.files {
            if excludedPaths.contains(group.path) { continue }
            let count = group.matches.reduce(0) { partial, match in
                partial + (isMatchExcluded(path: group.path, offset: match.offset) ? 0 : 1)
            }
            if count > 0 {
                fileCount += 1
                matchCount += count
                paths.append(group.path)
            }
        }
        return (fileCount, matchCount, paths)
    }

    private var allCollapsed: Bool {
        !response.files.isEmpty && response.files.allSatisfy { collapsedPaths.contains($0.path) }
    }

    public var body: some View {
        VStack(spacing: GlassTheme.Spacing.tight) {
            if !hasVault {
                noVaultState
            } else {
                controlsSection
                if let error = response.error, !error.isEmpty {
                    errorBanner(error)
                }
                if let statusBanner, !statusBanner.isEmpty {
                    infoBanner(statusBanner)
                }
                summaryBar
                resultsArea
            }
        }
        .padding(.horizontal, GlassTheme.Spacing.snug)
        .padding(.vertical, GlassTheme.Spacing.tight)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: focusTrigger) {
            guard hasVault else { return }
            await Task.yield()
            isQueryFocused = true
        }
        .task(id: taskRequest) {
            await runSearch(for: taskRequest)
        }
    }

    // MARK: - Controls

    private var controlsSection: some View {
        VStack(spacing: GlassTheme.Spacing.tight) {
            // 1. Search input with disclosure for Replace + Aa / W / .* toggles
            HStack(spacing: 4) {
                Button {
                    withAnimation(
                        GlassTheme.motion(GlassTheme.quickSpring, reduceMotion: reduceMotion)
                    ) {
                        isReplaceExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isReplaceExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 18)
                }
                .buttonStyle(.plain)
                .help(isReplaceExpanded ? "Hide Replace" : "Show Replace")
                .accessibilityLabel(isReplaceExpanded ? "Hide Replace" : "Show Replace")

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search in vault…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .focused($isQueryFocused)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                    HStack(spacing: 2) {
                        optionToggle("Aa", isOn: $caseSensitive, help: "Match Case")
                        optionToggle("W", isOn: $wholeWord, help: "Whole Word")
                        optionToggle(".*", isOn: $useRegex, help: "Regular Expression")
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                        .fill(Color.primary.opacity(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                                .strokeBorder(
                                    isQueryFocused
                                        ? Color.accentColor.opacity(0.6)
                                        : Color.primary.opacity(0.12),
                                    lineWidth: 1)
                        )
                )
            }

            // 2. Collapsible Replace Input + Replace All button
            if isReplaceExpanded {
                HStack(spacing: GlassTheme.Spacing.tight) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.2.squarepath")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Replace…", text: $replacement)
                            .textFieldStyle(.plain)
                            .font(.callout)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                            .fill(Color.primary.opacity(0.05))
                            .overlay(
                                RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                            )
                    )

                    Button("Replace All") {
                        triggerReplaceAll()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(
                        isBusy
                            || query.isEmpty
                            || response.error != nil
                            || response.truncated
                            || includedStats.matches == 0)
                    .help(
                        response.truncated
                            ? "The preview stopped at 1,000 matches. Narrow the search to replace."
                            : "Replace every match shown")
                }
                .padding(.leading, 18)
            }

            // 3. Secondary Filter Field (Path or #tag)
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                TextField("Path or #tag", text: $filterText)
                    .textFieldStyle(.plain)
                    .font(.caption)
                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filter")
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                    .fill(Color.primary.opacity(0.035))
                    .overlay(
                        RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                    )
            )
            .padding(.leading, 18)
        }
    }

    private func optionToggle(_ label: String, isOn: Binding<Bool>, help: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(label)
                .font(.caption2.monospaced().weight(isOn.wrappedValue ? .semibold : .regular))
                .foregroundStyle(isOn.wrappedValue ? Color.accentColor : .secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isOn.wrappedValue ? Color.accentColor.opacity(0.16) : .clear)
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    // MARK: - Banners & Summary

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(GlassTheme.StatusTone.error.foreground)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(3)
            Spacer(minLength: 0)
        }
        .padding(GlassTheme.Spacing.tight)
        .background(
            RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                .fill(GlassTheme.StatusTone.error.fill(opacity: 0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                        .strokeBorder(GlassTheme.StatusTone.error.border(opacity: 0.25), lineWidth: 1)
                )
        )
    }

    private func infoBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(GlassTheme.StatusTone.success.foreground)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(GlassTheme.Spacing.tight)
        .background(
            RoundedRectangle(cornerRadius: GlassTheme.Radius.small)
                .fill(GlassTheme.StatusTone.success.fill(opacity: 0.08))
        )
    }

    private var summaryBar: some View {
        let stats = includedStats
        return HStack(spacing: GlassTheme.Spacing.tight) {
            if isSearching {
                ProgressView()
                    .controlSize(.mini)
                Text("Searching…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if query.isEmpty {
                Text("Type to search across vault notes")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else if response.error == nil {
                let matchWord = stats.matches == 1 ? "match" : "matches"
                let noteWord = stats.files == 1 ? "note" : "notes"
                let suffix = response.truncated ? " (capped at 1,000)" : ""
                Text("\(stats.matches) \(matchWord) in \(stats.files) \(noteWord)\(suffix)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            if !response.files.isEmpty {
                Button {
                    if allCollapsed {
                        collapsedPaths.removeAll()
                    } else {
                        collapsedPaths = Set(response.files.map(\.path))
                    }
                } label: {
                    Image(
                        systemName: allCollapsed
                            ? "rectangle.expand.vertical" : "rectangle.compress.vertical"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(allCollapsed ? "Expand all" : "Collapse all")
                .accessibilityLabel(allCollapsed ? "Expand all" : "Collapse all")
            }
        }
        .padding(.top, 2)
        .overlay(alignment: .top) {
            Divider().opacity(0.35)
        }
    }

    // MARK: - Results Tree

    @ViewBuilder
    private var resultsArea: some View {
        if query.isEmpty {
            Spacer(minLength: 0)
        } else if response.files.isEmpty && !isSearching && response.error == nil {
            VStack(spacing: GlassTheme.Spacing.tight) {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text("No matches found")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if !filterText.isEmpty {
                    Text("Try clearing the path or #tag filter.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, GlassTheme.Spacing.loose)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(response.files) { group in
                        fileGroupView(group)
                    }
                }
                .padding(.bottom, GlassTheme.Spacing.snug)
            }
            .scrollContentBackground(.hidden)
        }
    }

    private func fileGroupView(_ group: VaultSearchFileGroup) -> some View {
        let isCollapsed = collapsedPaths.contains(group.path)
        let isFileExcluded = excludedPaths.contains(group.path)

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Button {
                    if isCollapsed {
                        collapsedPaths.remove(group.path)
                    } else {
                        collapsedPaths.insert(group.path)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                        Text(group.path)
                            .font(.caption.weight(isCollapsed ? .regular : .semibold))
                            .foregroundStyle(isFileExcluded ? .tertiary : .primary)
                            .strikethrough(isFileExcluded)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isReplaceExpanded {
                    Button {
                        if isFileExcluded {
                            excludedPaths.remove(group.path)
                        } else {
                            excludedPaths.insert(group.path)
                        }
                    } label: {
                        Image(systemName: isFileExcluded ? "plus.circle" : "xmark.circle")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(isFileExcluded ? "Include file in replace" : "Exclude file from replace")
                    .accessibilityLabel(
                        isFileExcluded ? "Include \(group.path)" : "Exclude \(group.path)")
                }

                Text("\(group.matches.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)

            if !isCollapsed {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(group.matches) { match in
                        matchRowView(group: group, match: match, isFileExcluded: isFileExcluded)
                    }
                }
                .padding(.leading, 14)
            }
        }
    }

    private func matchRowView(
        group: VaultSearchFileGroup,
        match: VaultSearchMatch,
        isFileExcluded: Bool
    ) -> some View {
        let key = matchKey(path: group.path, offset: match.offset)
        let isSelected = selectedMatchKey == key
        let isExcluded = isFileExcluded || excludedMatchKeys.contains(key)

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Button {
                selectedMatchKey = key
                onOpenMatch(group.path, match.offset)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(match.line)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        .frame(minWidth: 22, alignment: .trailing)

                    Text(renderedSnippet(for: match, isExcluded: isExcluded))
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .opacity(isExcluded ? 0.45 : 1.0)

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isReplaceExpanded && !isFileExcluded {
                Button {
                    if excludedMatchKeys.contains(key) {
                        excludedMatchKeys.remove(key)
                    } else {
                        excludedMatchKeys.insert(key)
                    }
                } label: {
                    Image(systemName: isExcluded ? "plus.circle" : "xmark")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(isExcluded ? "Include match" : "Exclude match")
                .accessibilityLabel(isExcluded ? "Include match" : "Exclude match")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : .clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            isSelected ? Color.accentColor.opacity(0.28) : .clear,
                            lineWidth: 1)
                )
        )
    }

    private var noVaultState: some View {
        VStack(spacing: GlassTheme.Spacing.tight) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text("No vault open")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Open a folder to search and replace across all Markdown notes.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
            Button("Open Vault…", action: onChooseVault)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(GlassTheme.Spacing.regular)
    }

    // MARK: - Search & Replace Helpers

    @MainActor
    private func runSearch(for request: VaultSearchTaskRequest) async {
        guard request.hasVault, !request.query.query.isEmpty else {
            response = .empty
            isSearching = false
            return
        }
        isSearching = true
        do {
            try await Task.sleep(for: .milliseconds(90))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        let result = await vault.searchVaultOffMain(request.query)
        guard !Task.isCancelled else { return }
        response = result
        isSearching = false
        // Drop stale exclusions that no longer correspond to returned files.
        let livePaths = Set(result.files.map(\.path))
        excludedPaths.formIntersection(livePaths)
    }

    private func triggerReplaceAll() {
        var excludedOffsets: [String: Set<UInt32>] = [:]
        for group in response.files {
            for match in group.matches
            where excludedMatchKeys.contains(matchKey(path: group.path, offset: match.offset)) {
                excludedOffsets[group.path, default: []].insert(match.offset)
            }
        }
        guard
            let plan = try? VaultReplacePlan.make(
                response: response,
                query: activeQuery,
                replacement: replacement,
                excludedPaths: excludedPaths,
                excludedOffsets: excludedOffsets)
        else { return }
        onReplaceAll(plan)
    }

    private func matchKey(path: String, offset: UInt32) -> String {
        "\(path):\(offset)"
    }

    private func isMatchExcluded(path: String, offset: UInt32) -> Bool {
        excludedPaths.contains(path) || excludedMatchKeys.contains(matchKey(path: path, offset: offset))
    }

    private func renderedSnippet(for match: VaultSearchMatch, isExcluded: Bool) -> AttributedString {
        let utf16 = match.lineText.utf16
        let startCount = min(Int(match.matchStart), utf16.count)
        let endCount = min(max(startCount, Int(match.matchEnd)), utf16.count)

        let startIndex = utf16.index(utf16.startIndex, offsetBy: startCount)
        let endIndex = utf16.index(utf16.startIndex, offsetBy: endCount)

        let prefix = String(utf16[utf16.startIndex..<startIndex]) ?? ""
        let matched = String(utf16[startIndex..<endIndex]) ?? ""
        let suffix = String(utf16[endIndex..<utf16.endIndex]) ?? ""

        var result = AttributedString(prefix)
        result.foregroundColor = .secondary

        var hit = AttributedString(matched)
        if isReplaceExpanded && !isExcluded, let replacementText = match.replacement {
            hit.strikethroughStyle = .single
            hit.foregroundColor = GlassTheme.StatusTone.error.foreground
            hit.backgroundColor = GlassTheme.StatusTone.error.fill
            result.append(hit)

            if !replacementText.isEmpty {
                let spacer = AttributedString(" ")
                result.append(spacer)
                var rep = AttributedString(replacementText)
                rep.foregroundColor = GlassTheme.StatusTone.success.foreground
                rep.backgroundColor = GlassTheme.StatusTone.success.fill
                result.append(rep)
            }
        } else {
            hit.foregroundColor = .primary
            hit.backgroundColor = Color.accentColor.opacity(0.20)
            result.append(hit)
        }

        var tail = AttributedString(suffix)
        tail.foregroundColor = .secondary
        result.append(tail)

        return result
    }
}
