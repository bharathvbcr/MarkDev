//
//  CommandPaletteSearchTests.swift
//  MarkDevKitTests
//
//  Bounded, render-safe palette content-search state.
//

import XCTest

@testable import MarkDevKit

final class CommandPaletteSearchStateTests: XCTestCase {
    private func result(_ name: String) -> Command {
        Command(
            title: name,
            symbol: "magnifyingglass",
            kind: .searchResult(URL(fileURLWithPath: "/vault/\(name).md"), line: 1))
    }

    func testSameQueryWithANewerIndexRevisionInvalidatesOldHits() {
        let old = CommandPaletteSearchRequest(
            query: "needle", contentRevision: 10, shouldSearch: true)
        let current = CommandPaletteSearchRequest(
            query: "needle", contentRevision: 11, shouldSearch: true)
        var state = CommandPaletteSearchState()
        let oldGeneration = state.begin(old)
        XCTAssertTrue(
            state.complete([result("Old")], for: old, generation: oldGeneration, limit: 8))

        let currentGeneration = state.begin(current)

        XCTAssertTrue(state.hits(for: current).isEmpty)
        XCTAssertTrue(state.isLoading(current))
        XCTAssertFalse(
            state.complete([result("Stale")], for: old, generation: oldGeneration, limit: 8))
        XCTAssertTrue(
            state.complete([result("Current")], for: current, generation: currentGeneration, limit: 8))
        XCTAssertEqual(state.hits(for: current).map(\.title), ["Current"])
    }

    func testEligibleSearchIsPendingBeforeItsTaskBeginsButIneligibleSearchIsNot() {
        let eligible = CommandPaletteSearchRequest(
            query: "note", contentRevision: 1, shouldSearch: true)
        let ineligible = CommandPaletteSearchRequest(
            query: "n", contentRevision: 1, shouldSearch: false)
        let state = CommandPaletteSearchState()

        XCTAssertTrue(state.isPending(eligible))
        XCTAssertFalse(state.isPending(ineligible))
    }

    func testRapidQueryReplacementRejectsTheCancelledQueryCompletion() {
        let first = CommandPaletteSearchRequest(
            query: "alpha", contentRevision: 3, shouldSearch: true)
        let second = CommandPaletteSearchRequest(
            query: "beta", contentRevision: 3, shouldSearch: true)
        var state = CommandPaletteSearchState()
        let firstGeneration = state.begin(first)
        let secondGeneration = state.begin(second)

        XCTAssertFalse(
            state.complete([result("Alpha")], for: first, generation: firstGeneration, limit: 8))
        XCTAssertTrue(state.hits(for: second).isEmpty)
        XCTAssertTrue(
            state.complete([result("Beta")], for: second, generation: secondGeneration, limit: 8))
        XCTAssertEqual(state.hits(for: second).map(\.title), ["Beta"])
    }

    func testContentHitsStayBoundedAtTheStateBoundary() {
        let request = CommandPaletteSearchRequest(
            query: "note", contentRevision: 1, shouldSearch: true)
        var state = CommandPaletteSearchState()
        let generation = state.begin(request)

        XCTAssertTrue(
            state.complete(
                (0..<100).map { result("Note \($0)") },
                for: request,
                generation: generation,
                limit: 8))
        XCTAssertEqual(state.hits(for: request).count, 8)
    }

    func testResetInvalidatesAnInFlightContentSearch() {
        let request = CommandPaletteSearchRequest(
            query: "note", contentRevision: 1, shouldSearch: true)
        var state = CommandPaletteSearchState()
        let generation = state.begin(request)

        state.reset()

        XCTAssertFalse(
            state.complete([result("Late")], for: request, generation: generation, limit: 8))
        XCTAssertTrue(state.hits(for: request).isEmpty)
        XCTAssertFalse(state.isLoading(request))
    }

    func testReadingHitsRepeatedlyDoesNotAdvanceOrMutateSearchState() {
        let request = CommandPaletteSearchRequest(
            query: "note", contentRevision: 1, shouldSearch: true)
        var state = CommandPaletteSearchState()
        let generation = state.begin(request)
        _ = state.complete([result("One")], for: request, generation: generation, limit: 8)
        let revision = state.generation

        XCTAssertEqual(state.hits(for: request).map(\.title), ["One"])
        XCTAssertEqual(state.hits(for: request).map(\.title), ["One"])
        XCTAssertEqual(state.generation, revision, "render-time reads must not mutate the cache")
    }
}

final class CommandPaletteSearchWiringTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)
    }

    private func slice(_ source: String, from start: String, until end: String) throws -> Substring {
        let lower = try XCTUnwrap(source.range(of: start)?.lowerBound)
        let upper = try XCTUnwrap(
            source.range(of: end, range: lower..<source.endIndex)?.lowerBound)
        return source[lower..<upper]
    }

    func testPaletteContentSearchLeavesMainActorAndRejectsLatePublication() throws {
        let paletteSource = try source("app/MarkDevKit/Workspace/CommandPalette.swift")
        let workspaceSource = try source("app/MarkDev/WorkspaceView.swift")
        let vaultSource = try source("app/MarkDevKit/Vault/VaultIndex.swift")
        let refresh = try slice(
            paletteSource,
            from: "private func refreshContent(",
            until: "private func resetHighlight(")
        let commandProjection = try slice(
            workspaceSource,
            from: "private func contentSearchCommands(",
            until: "private func run(_ command:")
        let offMain = try slice(
            vaultSource,
            from: "public func searchOffMain(",
            until: "public func resolve(")

        let awaitedSearch = try XCTUnwrap(
            refresh.range(of: "let hits = await contentSearch(request.query)"))
        let publication = try XCTUnwrap(
            refresh.range(
                of: "contentState.complete(",
                range: awaitedSearch.upperBound..<refresh.endIndex))
        let postAwaitGuard = refresh[awaitedSearch.upperBound..<publication.lowerBound]

        XCTAssertTrue(refresh.contains("let hits = await contentSearch(request.query)"))
        XCTAssertTrue(
            postAwaitGuard.contains("guard !Task.isCancelled"),
            "cancellation must be sampled after blocking work returns and before publication")
        XCTAssertTrue(refresh.contains("contentState.complete("))
        XCTAssertTrue(refresh.contains("generation: generation"))
        XCTAssertTrue(
            workspaceSource.contains("? nil : { await contentSearchCommands(for: $0) }"),
            "the palette must await the async content-search adapter")
        XCTAssertTrue(commandProjection.contains("async -> [Command]"))
        XCTAssertTrue(commandProjection.contains("await vault.searchOffMain("))
        XCTAssertFalse(
            commandProjection.contains("vault.search("),
            "the synchronous Rust call must never return to the MainActor UI seam")
        XCTAssertTrue(offMain.contains("Task.detached"))
        XCTAssertTrue(offMain.contains("withTaskCancellationHandler"))
        XCTAssertTrue(offMain.contains("expectedIdentity"))
    }

    func testPaletteDoesNotSuppressContentSearchAndOffersVaultSearchHandoff() throws {
        let paletteSource = try source("app/MarkDevKit/Workspace/CommandPalette.swift")
        XCTAssertFalse(
            paletteSource.contains("contentThreshold"),
            "content search must not be silently suppressed when 5+ titles match")
        XCTAssertTrue(
            paletteSource.contains("Show all results in Vault Search"),
            "palette should offer a hand-off to the sidebar Vault Search panel")
        XCTAssertTrue(
            paletteSource.contains("Text(\"In Notes\")"),
            "palette should label note content hits under an In Notes section")
    }
}
