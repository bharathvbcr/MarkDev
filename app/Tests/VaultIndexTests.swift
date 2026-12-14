//
//  VaultIndexTests.swift
//  MarkDevKitTests
//

import XCTest

@testable import MarkDevKit

@MainActor
final class VaultIndexTests: XCTestCase {
    private func makeDirectory(named name: String = "Vault") throws -> URL {
        let parent = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevVaultIndex-\(UUID().uuidString)")
        let directory = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func write(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func testRemoteAuthorityRootCannotBeCollapsedIntoALocalVaultPath() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Local", to: root.appendingPathComponent("Local.md"))
        let hostile = try XCTUnwrap(URL(string: "file://remote.example\(root.path)/"))
        let vault = VaultIndex()

        vault.open(hostile)

        XCTAssertNil(vault.root)
        XCTAssertEqual(vault.noteCount, 0)
        XCTAssertTrue(vault.notePaths().isEmpty)
    }

    func testQueriesCrossTheSwiftRustBoundary() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Alpha\n\nLinks to [[Béta#Details]]. #swift", to: root.appendingPathComponent("Alpha.md"))
        try write("# Béta\n\n## Details\n\nBody text", to: root.appendingPathComponent("Beta.md"))

        let vault = VaultIndex()
        vault.open(root)

        XCTAssertEqual(vault.noteCount, 2)
        let status = try XCTUnwrap(vault.initialScanStatus)
        XCTAssertTrue(status.isComplete)
        XCTAssertTrue(status.scanPerformed)
        XCTAssertEqual(status.discoveredFiles, 2)
        XCTAssertEqual(status.selectedFiles, 2)
        XCTAssertEqual(status.indexedFiles, 2)
        XCTAssertEqual(status.skippedFiles, 0)
        XCTAssertEqual(status.indexedBytes, status.selectedBytes)
        XCTAssertEqual(Set(vault.notePaths()), ["Alpha.md", "Beta.md"])
        XCTAssertEqual(vault.backlinks(for: "Beta.md").map(\.path), ["Alpha.md"])
        XCTAssertEqual(vault.outline(for: "Beta.md").map(\.text), ["Béta", "Details"])
        XCTAssertEqual(vault.tags(), [TagCount(tag: "swift", count: 1)])
        XCTAssertEqual(vault.search("body").first?.path, "Beta.md")
        XCTAssertEqual(vault.resolve(target: "Béta", anchor: "Details")?.path, "Beta.md")
        XCTAssertNotNil(vault.resolve(target: "Béta", anchor: "Details")?.offset)
    }

    func testUpdateUsesUnsavedEditorText() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Alpha\n", to: root.appendingPathComponent("Alpha.md"))
        try write("# Beta\n", to: root.appendingPathComponent("Beta.md"))

        let vault = VaultIndex()
        vault.open(root)
        XCTAssertTrue(vault.backlinks(for: "Beta.md").isEmpty)

        XCTAssertEqual(
            vault.update(path: "Alpha.md", text: "# Alpha\n\n[[Beta]]"), .changed)

        XCTAssertEqual(vault.backlinks(for: "Beta.md").map(\.path), ["Alpha.md"])
    }

    func testUpdateIsLengthDelimitedAndNoOpDoesNotInvalidateReaders() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Alpha\n", to: root.appendingPathComponent("Alpha.md"))

        let vault = VaultIndex()
        vault.open(root)
        let initialRevision = vault.contentRevision
        XCTAssertEqual(vault.update(path: "Alpha.md", text: "# Alpha\n"), .unchanged)
        XCTAssertEqual(vault.contentRevision, initialRevision)

        let embeddedNUL = "# Alpha\nbefore\0needle-after-nul"
        XCTAssertEqual(vault.update(path: "Alpha.md", text: embeddedNUL), .changed)
        XCTAssertEqual(vault.search("needle-after-nul").map(\.path), ["Alpha.md"])
        let changedRevision = vault.contentRevision
        XCTAssertEqual(vault.update(path: "Alpha.md", text: embeddedNUL), .unchanged)
        XCTAssertEqual(vault.contentRevision, changedRevision)
    }

    func testVaultBoundaryRejectsOversizedPathsTextAndQueries() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Alpha\n", to: root.appendingPathComponent("Alpha.md"))

        let vault = VaultIndex()
        vault.open(root)
        let revision = vault.contentRevision
        XCTAssertEqual(
            vault.update(path: String(repeating: "p", count: 4_097), text: "# nope"),
            .rejected)
        XCTAssertEqual(
            vault.update(
                path: "Alpha.md",
                text: String(repeating: "x", count: FileTree.defaultMaximumNoteBytes + 1)),
            .rejected)
        XCTAssertEqual(vault.contentRevision, revision)
        XCTAssertTrue(vault.search(String(repeating: "q", count: 4_097)).isEmpty)
        XCTAssertNil(vault.resolve(target: "Alpha\0ignored"))
    }

    func testInitialScanStatusReportsSkippedOversizedNoteAsIncomplete() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Small", to: root.appendingPathComponent("Small.md"))
        let oversized = root.appendingPathComponent("Oversized.md")
        XCTAssertTrue(FileManager.default.createFile(atPath: oversized.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: oversized)
        try handle.truncate(atOffset: UInt64(FileTree.defaultMaximumNoteBytes + 1))
        try handle.close()

        let vault = VaultIndex()
        vault.open(root)

        let status = try XCTUnwrap(vault.initialScanStatus)
        XCTAssertFalse(status.isComplete)
        XCTAssertEqual(status.discoveredFiles, 2)
        XCTAssertEqual(status.selectedFiles, 1)
        XCTAssertEqual(status.indexedFiles, 1)
        XCTAssertEqual(status.skippedFiles, 1)
        XCTAssertEqual(status.oversizedFiles, 1)
    }

    // MARK: - Rename with link rewriting

    func testRenameNoteMovesTheFileAndRewritesLinksAcrossTheVault() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Roadmap", to: root.appendingPathComponent("Roadmap.md"))
        try write(
            "See [[Roadmap]] and [file](Roadmap.md).\n",
            to: root.appendingPathComponent("Diary.md"))

        let vault = VaultIndex()
        vault.open(root)

        let outcome = try XCTUnwrap(vault.renameNote(from: "Roadmap.md", to: "Plans/Map.md"))

        XCTAssertEqual(outcome.rewrittenNotes, 1)
        XCTAssertEqual(outcome.rewrittenLinks, 2)
        XCTAssertEqual(outcome.failedRewrites, 0)
        XCTAssertTrue(outcome.isComplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Roadmap.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Plans/Map.md").path))

        let diary = try String(contentsOf: root.appendingPathComponent("Diary.md"), encoding: .utf8)
        XCTAssertEqual(diary, "See [[Map]] and [file](Plans/Map.md).\n")

        // The index answers for the new path and not the old one.
        XCTAssertEqual(vault.notePaths(), ["Diary.md", "Plans/Map.md"])
        // The old *path* spelling is gone; the note's TITLE still resolves,
        // which is correct — titles follow the note wherever it lives.
        XCTAssertNil(vault.resolve(target: "Projects/Roadmap"))
        XCTAssertEqual(vault.resolve(target: "Roadmap")?.path, "Plans/Map.md")
        XCTAssertEqual(vault.resolve(target: "Map")?.path, "Plans/Map.md")
    }

    func testRenameNoteRefusesADestinationThatAlreadyExists() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# A", to: root.appendingPathComponent("A.md"))
        try write("# B", to: root.appendingPathComponent("B.md"))

        let vault = VaultIndex()
        vault.open(root)

        XCTAssertNil(vault.renameNote(from: "A.md", to: "B.md"))
        // Nothing moved on disk either — the refusal is real.
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("A.md").path))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("B.md"), encoding: .utf8), "# B")
    }

    func testRemoveNoteForgetsANoteWithoutTouchingAnythingElse() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Alpha\n[[Beta]]", to: root.appendingPathComponent("Alpha.md"))
        try write("# Beta", to: root.appendingPathComponent("Beta.md"))

        let vault = VaultIndex()
        vault.open(root)
        vault.removeNote("Beta.md")

        XCTAssertEqual(vault.notePaths(), ["Alpha.md"])
        XCTAssertTrue(vault.backlinks(for: "Beta.md").isEmpty)
        // The file itself is the caller's business; only the index changed.
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Beta.md").path))
    }

    func testRelativePathsRejectSiblingPrefixAndTraversal() throws {
        let root = try makeDirectory(named: "Vault")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let note = root.appendingPathComponent("Note.md")
        try write("# Note", to: note)
        let sibling = root.deletingLastPathComponent()
            .appendingPathComponent("Vault-copy/Outside.md")
        let remoteAuthority = try XCTUnwrap(
            URL(string: "file://remote.example\(note.path)"))

        let vault = VaultIndex()
        vault.open(root)

        XCTAssertEqual(vault.relativePath(for: note), "Note.md")
        XCTAssertNil(vault.relativePath(for: sibling))
        XCTAssertNil(vault.relativePath(for: remoteAuthority))
        XCTAssertNil(vault.url(for: "../Outside.md"))
        XCTAssertNil(vault.url(for: ""))
    }

    func testSearchRejectsNonPositiveLimits() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Note\n\nsearchable", to: root.appendingPathComponent("Note.md"))

        let vault = VaultIndex()
        vault.open(root)

        XCTAssertEqual(vault.search("searchable", limit: 0), [])
        XCTAssertEqual(vault.search("searchable", limit: -1), [])
    }

    func testOffMainSearchMatchesTheSynchronousIndexQuery() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Alpha\n\nneedle one", to: root.appendingPathComponent("Alpha.md"))
        try write("# Beta\n\nneedle needle two", to: root.appendingPathComponent("Beta.md"))
        let vault = VaultIndex()
        vault.open(root)

        let expected = vault.search("needle", limit: 8)
        let actual = await vault.searchOffMain("needle", limit: 8)

        XCTAssertEqual(actual, expected)
    }

    func testAlreadyCancelledOffMainSearchNeverPublishesHits() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Alpha\n\nneedle", to: root.appendingPathComponent("Alpha.md"))
        let vault = VaultIndex()
        vault.open(root)

        let task = Task { () -> [SearchHit] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await vault.searchOffMain("needle", limit: 8)
        }

        let result = await task.value
        XCTAssertTrue(result.isEmpty)
    }

    func testInitialScanStatusDecodesTopSkippedDirectoriesAndFormatsSummary() throws {
        let json = """
            {
              "scan_performed": true,
              "visited_entries": 100000,
              "discovered_files": 12,
              "discovered_bytes": 1024,
              "selected_files": 12,
              "selected_bytes": 1024,
              "indexed_files": 12,
              "indexed_bytes": 1024,
              "skipped_files": 0,
              "skipped_symlinks": 0,
              "unreadable_directories": 0,
              "unreadable_entries": 0,
              "unreadable_files": 0,
              "oversized_files": 0,
              "hit_depth_limit": false,
              "hit_entry_limit": true,
              "hit_total_byte_limit": false,
              "top_skipped_directories": [
                { "path": "huge_unignored", "count": 99980 }
              ]
            }
            """
        let status = try JSONDecoder().decode(
            VaultInitialScanStatus.self, from: Data(json.utf8))

        XCTAssertFalse(status.isComplete)
        XCTAssertEqual(
            status.topSkippedDirectories,
            [SkippedDirectoryStat(path: "huge_unignored", count: 99_980)])
        XCTAssertTrue(status.incompleteSummaryMessage.contains("entry limit"))
        XCTAssertTrue(status.incompleteSummaryMessage.contains("huge_unignored"))
    }

    func testRenameDirectoryOffMainMovesDescendantsAndRewritesLinks() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let guides = root.appendingPathComponent("Guides", isDirectory: true)
        try FileManager.default.createDirectory(at: guides, withIntermediateDirectories: true)
        try write("# Setup\n", to: guides.appendingPathComponent("Setup.md"))
        let indexFile = root.appendingPathComponent("Index.md")
        try write(
            "# Index\n\nSee [[Guides/Setup]] and [Setup](Guides/Setup.md).\n",
            to: indexFile)

        let vault = VaultIndex()
        vault.open(root)

        let outcome = try await vault.renameDirectoryOffMain(from: "Guides", to: "Docs")

        XCTAssertTrue(outcome.isComplete)
        XCTAssertEqual(outcome.rewrittenNotes, 1)
        XCTAssertEqual(outcome.rewrittenLinks, 2)
        XCTAssertEqual(outcome.failedRewrites, 0)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("Docs/Setup.md").path))
        let updated = try String(contentsOf: indexFile, encoding: .utf8)
        XCTAssertTrue(updated.contains("[[Docs/Setup]]"))
        XCTAssertTrue(updated.contains("[Setup](Docs/Setup.md)"))
    }

    func testStructuredVaultSearchOffMainSupportsOptionsFiltersAndInvalidRegex() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let docsDir = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try write(
            "# Guide #work\n\n🚀 VaultIndex and vaultindex\nVaultIndexer",
            to: docsDir.appendingPathComponent("Guide.md"))
        try write(
            "# Other\n\nVaultIndex elsewhere",
            to: root.appendingPathComponent("Other.md"))

        let vault = VaultIndex()
        vault.open(root)

        let query = VaultSearchQuery(
            query: "VaultIndex",
            caseSensitive: true,
            wholeWord: true,
            regex: false,
            pathPrefix: "docs/",
            tag: "work",
            replaceWith: "WorkspaceIndex",
            limit: 100)
        let response = await vault.searchVaultOffMain(query)

        XCTAssertNil(response.error)
        XCTAssertFalse(response.truncated)
        XCTAssertEqual(response.totalMatches, 1)
        XCTAssertEqual(response.files.count, 1)
        let group = try XCTUnwrap(response.files.first)
        XCTAssertEqual(group.path, "docs/Guide.md")
        XCTAssertEqual(group.matches.count, 1)
        let match = try XCTUnwrap(group.matches.first)
        XCTAssertEqual(match.line, 3)
        XCTAssertEqual(match.replacement, "WorkspaceIndex")
        let expectedOffset = "# Guide #work\n\n🚀 ".utf16.count
        XCTAssertEqual(Int(match.offset), expectedOffset)
        XCTAssertEqual(Int(match.length), "VaultIndex".utf16.count)

        let invalid = await vault.searchVaultOffMain(
            VaultSearchQuery(query: "[unclosed", regex: true))
        XCTAssertNotNil(invalid.error)
        XCTAssertTrue(invalid.files.isEmpty)
    }

    func testReplaceInVaultOffMainRespectsExclusionsAndUpdatesIndex() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let alphaURL = root.appendingPathComponent("Alpha.md")
        let betaURL = root.appendingPathComponent("Beta.md")
        try write("old one\nold two\n", to: alphaURL)
        try write("old beta\n", to: betaURL)

        let vault = VaultIndex()
        vault.open(root)

        let preview = await vault.searchVaultOffMain(VaultSearchQuery(query: "old"))
        let alphaFirstOffset = try XCTUnwrap(
            preview.files.first(where: { $0.path == "Alpha.md" })?.matches.first?.offset)

        let plan = try VaultReplacePlan.make(
            response: preview,
            query: VaultSearchQuery(query: "old"),
            replacement: "new",
            excludedPaths: ["Beta.md"],
            excludedOffsets: ["Alpha.md": [alphaFirstOffset]])
        XCTAssertEqual(plan.affectedPaths, ["Alpha.md"])
        XCTAssertEqual(plan.matchCount, 1)
        let outcome = try await vault.replaceInVaultOffMain(plan.request)

        XCTAssertTrue(outcome.complete)
        XCTAssertEqual(outcome.replacedFiles, 1)
        XCTAssertEqual(outcome.replacedMatches, 1)
        XCTAssertTrue(outcome.failedFiles.isEmpty)
        XCTAssertTrue(outcome.skippedFiles.isEmpty)
        XCTAssertEqual(try String(contentsOf: alphaURL, encoding: .utf8), "old one\nnew two\n")
        XCTAssertEqual(try String(contentsOf: betaURL, encoding: .utf8), "old beta\n")

        let after = await vault.searchVaultOffMain(VaultSearchQuery(query: "new"))
        XCTAssertEqual(after.totalMatches, 1)
        XCTAssertEqual(after.files.first?.path, "Alpha.md")
    }

    func testVaultSearchFilterParsesPathPrefixAndTag() {
        let both = VaultSearchFilter.parse("architecture/ #docs")
        XCTAssertEqual(both.pathPrefix, "architecture/")
        XCTAssertEqual(both.tag, "docs")

        let tagOnly = VaultSearchFilter.parse("#release")
        XCTAssertNil(tagOnly.pathPrefix)
        XCTAssertEqual(tagOnly.tag, "release")

        let empty = VaultSearchFilter.parse("   #  ")
        XCTAssertNil(empty.pathPrefix)
        XCTAssertNil(empty.tag)
    }

    func testReplaceLeavesAFileThatChangedOnDiskSinceThePreview() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let alphaURL = root.appendingPathComponent("Alpha.md")
        let betaURL = root.appendingPathComponent("Beta.md")
        try write("old alpha\n", to: alphaURL)
        try write("old beta\n", to: betaURL)

        let vault = VaultIndex()
        vault.open(root)
        let preview = await vault.searchVaultOffMain(VaultSearchQuery(query: "old"))
        let plan = try VaultReplacePlan.make(
            response: preview,
            query: VaultSearchQuery(query: "old"),
            replacement: "new",
            excludedPaths: [],
            excludedOffsets: [:])
        // Written behind the index's back, as an editor in another app would.
        try write("old beta\nplus a line written elsewhere\n", to: betaURL)

        let outcome = try await vault.replaceInVaultOffMain(plan.request)

        XCTAssertFalse(outcome.complete)
        XCTAssertEqual(outcome.replacedFiles, 1)
        XCTAssertEqual(outcome.staleFiles, ["Beta.md"])
        XCTAssertEqual(try String(contentsOf: alphaURL, encoding: .utf8), "new alpha\n")
        XCTAssertEqual(
            try String(contentsOf: betaURL, encoding: .utf8),
            "old beta\nplus a line written elsewhere\n")
    }

    func testReplacePlanRefusesATruncatedPreview() {
        let group = VaultSearchFileGroup(
            path: "A.md",
            title: "A",
            fingerprint: "f",
            matches: [
                VaultSearchMatch(
                    line: 1, offset: 0, length: 3, lineText: "old", matchStart: 0, matchEnd: 3)
            ])
        let truncated = VaultSearchResponse(
            files: [group], totalMatches: 1_000, truncated: true, error: nil)

        XCTAssertThrowsError(
            try VaultReplacePlan.make(
                response: truncated,
                query: VaultSearchQuery(query: "old"),
                replacement: "new",
                excludedPaths: [],
                excludedOffsets: [:])
        ) { error in
            XCTAssertEqual(error as? VaultReplacePlanError, .previewTruncated)
        }
    }

    func testReplacePlanSkippingUnsavedNotesDropsThemFromTheRequest() throws {
        func group(_ path: String) -> VaultSearchFileGroup {
            VaultSearchFileGroup(
                path: path,
                title: path,
                fingerprint: "fp-\(path)",
                matches: [
                    VaultSearchMatch(
                        line: 1, offset: 0, length: 3, lineText: "old", matchStart: 0, matchEnd: 3)
                ])
        }
        let response = VaultSearchResponse(
            files: [group("A.md"), group("B.md")], totalMatches: 2, truncated: false, error: nil)
        let plan = try VaultReplacePlan.make(
            response: response,
            query: VaultSearchQuery(query: "old"),
            replacement: "new",
            excludedPaths: [],
            excludedOffsets: [:])
        XCTAssertEqual(plan.request.expectedFingerprints, ["A.md": "fp-A.md", "B.md": "fp-B.md"])

        let narrowed = plan.skipping(["B.md", "Unrelated.md"])

        XCTAssertEqual(narrowed.affectedPaths, ["A.md"])
        XCTAssertEqual(narrowed.matchCount, 1)
        XCTAssertEqual(narrowed.request.expectedFingerprints, ["A.md": "fp-A.md"])
        XCTAssertTrue(narrowed.request.excludedPaths.contains("B.md"))
    }

    func testBackgroundEnqueueCoalescesAndNotifiesObserversOnMainActor() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try write("# Alpha\n\nBody.", to: root.appendingPathComponent("Alpha.md"))
        try write("# Beta\n\nBody.", to: root.appendingPathComponent("Beta.md"))

        let vault = VaultIndex()
        vault.open(root)

        var observedRevisions: [UInt64] = []
        let token = vault.observeSnapshots { revision in
            observedRevisions.append(revision)
        }
        defer { vault.removeSnapshotObserver(token) }

        for i in 0..<25 {
            vault.enqueueUpdate(
                path: "Beta.md",
                text: "# Beta rev \(i)\n\nLinks to [[Alpha]] and mentions Beta token rev\(i).")
        }
        let published = await vault.flushAsync()

        XCTAssertGreaterThan(published, 0)
        XCTAssertEqual(vault.snapshotRevision, published)
        XCTAssertTrue(observedRevisions.contains(published))

        let inspector = await vault.inspectorSnapshotOffMain(for: "Alpha.md")
        XCTAssertEqual(inspector.revision, published)
        XCTAssertEqual(inspector.backlinks.map(\.path), ["Beta.md"])

        let hits = await vault.searchOffMain("rev24", limit: 5)
        XCTAssertEqual(hits.map(\.path), ["Beta.md"])

        vault.enqueueRemove("Beta.md")
        let afterRemove = await vault.flushAsync()
        XCTAssertGreaterThan(afterRemove, published)
        XCTAssertEqual(vault.noteCount, 1)
        XCTAssertTrue(vault.backlinks(for: "Alpha.md").isEmpty)
    }

    func testConcurrentOffMainReadsWorkAlongsideBackgroundUpdates() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        for i in 0..<20 {
            try write(
                "# Note \(i)\n\nLinks to [[Note \((i + 1) % 20)]] and shared keyword.",
                to: root.appendingPathComponent("Note \(i).md"))
        }

        let vault = VaultIndex()
        vault.open(root)

        async let searchHits = vault.searchOffMain("shared", limit: 20)
        async let graph = vault.graphOffMain()
        async let inspector = vault.inspectorSnapshotOffMain(for: "Note 0.md")

        vault.enqueueUpdate(
            path: "Note 0.md",
            text: "# Note 0\n\nLinks to [[Note 1]] and updated keyword.")

        let (hits, graphResult, inspectorResult) = await (searchHits, graph, inspector)
        XCTAssertFalse(hits.isEmpty)
        XCTAssertEqual(graphResult.nodes.count, 20)
        XCTAssertFalse(inspectorResult.backlinks.isEmpty)

        _ = await vault.flushAsync()
        let updatedHits = await vault.searchOffMain("updated", limit: 5)
        XCTAssertEqual(updatedHits.map(\.path), ["Note 0.md"])
    }

    func testReplacedVaultHandleIsReleasedOffTheMainThread() async throws {
        let first = try makeDirectory()
        let second = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: second.deletingLastPathComponent())
        }
        try write("# A\n", to: first.appendingPathComponent("A.md"))
        try write("# B\n", to: second.appendingPathComponent("B.md"))
        let releases = ThreadProbe()
        VaultIndex.handleReleasedForTesting = { onMain in releases.record(onMain) }
        defer { VaultIndex.handleReleasedForTesting = nil }

        let vault = VaultIndex()
        vault.open(first)
        vault.open(second)

        let onMain = try await releases.first(within: .seconds(10))
        XCTAssertFalse(
            onMain,
            "switching vaults joined the old Rust indexing worker on the main thread")
        withExtendedLifetime(vault) {}
    }

    func testDirectoryRenameStartedBeforeAVaultSwitchNeverLandsAfterIt() async throws {
        let first = try makeDirectory()
        let second = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: second.deletingLastPathComponent())
        }
        let guides = first.appendingPathComponent("Guides", isDirectory: true)
        try FileManager.default.createDirectory(at: guides, withIntermediateDirectories: true)
        try write("# Setup\n", to: guides.appendingPathComponent("Setup.md"))
        try write("# Other\n", to: second.appendingPathComponent("Other.md"))
        let moved = first.appendingPathComponent("Docs/Setup.md").path
        let gate = MutationGate()
        VaultIndex.mutationWillReachCoreForTesting = { gate.enterAndWait() }
        defer { VaultIndex.mutationWillReachCoreForTesting = nil }

        let vault = VaultIndex()
        vault.open(first)
        let rename = Task { try await vault.renameDirectoryOffMain(from: "Guides", to: "Docs") }
        try await gate.waitUntilEntered(within: .seconds(10))
        // Released from off the main thread, which the switch may block.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { gate.release() }

        vault.open(second)
        let movedWhenSwitchReturned = FileManager.default.fileExists(atPath: moved)
        _ = try? await rename.value
        let movedEventually = FileManager.default.fileExists(atPath: moved)

        XCTAssertEqual(
            movedWhenSwitchReturned, movedEventually,
            "a rename admitted before the vault switch landed on the old vault after it")
    }
}

/// Records which thread each call came from.
private final class ThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [Bool] = []

    func record(_ onMain: Bool) {
        lock.withLock { calls.append(onMain) }
    }

    func first(within limit: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if let first = lock.withLock({ calls.first }) { return first }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ProbeTimeout(description: "no vault handle was released within \(limit)")
    }
}

private struct ProbeTimeout: Error, CustomStringConvertible {
    let description: String
}

/// Holds a mutation at the point it is about to reach the core.
private final class MutationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private let released = DispatchSemaphore(value: 0)

    func enterAndWait() {
        let first = lock.withLock { () -> Bool in
            defer { entered = true }
            return !entered
        }
        if first { released.wait() }
    }

    func release() { released.signal() }

    func waitUntilEntered(within limit: Duration) async throws {
        let deadline = ContinuousClock.now + limit
        while !lock.withLock({ entered }) {
            guard ContinuousClock.now < deadline else {
                XCTFail("the rename never reached the core")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
