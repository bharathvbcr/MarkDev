//
//  SpecConformanceCorpusTests.swift
//  MarkDevKitTests
//
//  Cross-surface Markdown conformance harness driven by the exact same JSON
//  corpus under core/tests/fixtures/spec_corpus/ as core/tests/spec_corpus.rs.
//  Verifies CommonMark, GFM, and Obsidian-conflict parity across:
//  - ParsedDocument (one-shot FFI)
//  - IncrementalDocument (incremental FFI + edit replay)
//  - MarkdownTextView (TextKit 2 layout invariants)
//  - HTMLExporter (standalone HTML + vault site export)
//

import AppKit
import XCTest

@testable import MarkDevKit

private struct CorpusEdit: Decodable, Sendable {
    let utf16Start: Int
    let utf16Length: Int
    let replacement: String

    enum CodingKeys: String, CodingKey {
        case utf16Start = "utf16_start"
        case utf16Length = "utf16_length"
        case replacement
    }
}

private struct DialectExpectation: Decodable, Sendable {
    let spanKindCounts: [String: Int]
    let blockKindCounts: [String: Int]
    let htmlContains: [String]
    let htmlExcludes: [String]

    enum CodingKeys: String, CodingKey {
        case spanKindCounts = "span_kind_counts"
        case blockKindCounts = "block_kind_counts"
        case htmlContains = "html_contains"
        case htmlExcludes = "html_excludes"
    }
}

private struct CorpusFixture: Decodable, Sendable {
    let id: String
    let category: String
    let markdown: String
    let incrementalEdits: [CorpusEdit]
    let strictGFM: DialectExpectation
    let obsidianVault: DialectExpectation

    enum CodingKeys: String, CodingKey {
        case id
        case category
        case markdown
        case incrementalEdits = "incremental_edits"
        case strictGFM = "strict_gfm"
        case obsidianVault = "obsidian_vault"
    }
}

final class SpecConformanceCorpusTests: XCTestCase {
    private static let corpusFiles = [
        "commonmark_core.json",
        "gfm_extensions.json",
        "obsidian_conflicts.json",
    ]

    private func resolveCorpusDirectory() throws -> URL {
        if let bundled = Bundle(for: Self.self).url(
            forResource: "spec_corpus", withExtension: nil)
        {
            return bundled
        }
        // Fallback for direct SwiftPM / source-tree test runs where the folder
        // resource was not copied into the test bundle.
        let sourceTree = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // app/Tests
            .deletingLastPathComponent()  // app
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("core/tests/fixtures/spec_corpus", isDirectory: true)
        if FileManager.default.fileExists(atPath: sourceTree.path) {
            return sourceTree
        }
        throw XCTSkip("Unable to locate shared spec_corpus directory")
    }

    private func loadCorpus() throws -> [CorpusFixture] {
        let dir = try resolveCorpusDirectory()
        let decoder = JSONDecoder()
        var fixtures: [CorpusFixture] = []
        for fileName in Self.corpusFiles {
            let fileURL = dir.appendingPathComponent(fileName)
            let data = try Data(contentsOf: fileURL)
            let decoded = try decoder.decode([CorpusFixture].self, from: data)
            XCTAssertFalse(decoded.isEmpty, "\(fileName) must contain at least one fixture")
            fixtures.append(contentsOf: decoded)
        }
        return fixtures
    }

    private func spanKindName(_ kind: SpanKind) -> String {
        switch kind {
        case .emphasis: "emphasis"
        case .strong: "strong"
        case .strikethrough: "strikethrough"
        case .superscript: "superscript"
        case .subscript: "subscript"
        case .inlineCode: "inlineCode"
        case .link: "link"
        case .wikiLink: "wikiLink"
        case .image: "image"
        case .inlineMath: "inlineMath"
        case .heading: "heading"
        case .taskMarker: "taskMarker"
        case .footnoteReference: "footnoteReference"
        case .tag: "tag"
        case .highlight: "highlight"
        case .inlineHTML: "inlineHTML"
        case .comment: "comment"
        case .inlineFootnote: "inlineFootnote"
        }
    }

    private func blockKindName(_ kind: BlockKind) -> String {
        switch kind {
        case .paragraph: "paragraph"
        case .heading: "heading"
        case .codeBlock: "codeBlock"
        case .mermaidBlock: "mermaidBlock"
        case .mathBlock: "mathBlock"
        case .table: "table"
        case .tableHead: "tableHead"
        case .tableRow: "tableRow"
        case .tableCell: "tableCell"
        case .blockQuote: "blockQuote"
        case .callout: "callout"
        case .list: "list"
        case .listItem: "listItem"
        case .rule: "rule"
        case .frontmatter: "frontmatter"
        case .footnoteDefinition: "footnoteDefinition"
        case .htmlBlock: "htmlBlock"
        case .definitionList: "definitionList"
        case .definitionListTitle: "definitionListTitle"
        case .definitionListDefinition: "definitionListDefinition"
        case .linkReferenceDefinition: "linkReferenceDefinition"
        }
    }

    private func countSpans(_ spans: [StyleSpan]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for span in spans {
            counts[spanKindName(span.kind), default: 0] += 1
        }
        return counts
    }

    private func countBlocks(_ blocks: [BlockDescriptor]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for block in blocks {
            counts[blockKindName(block.kind), default: 0] += 1
        }
        return counts
    }

    private func extractMainBody(_ html: String) -> String {
        guard let startRange = html.range(of: "<main>"),
            let endRange = html.range(of: "</main>", range: startRange.upperBound..<html.endIndex)
        else {
            return html
        }
        return String(html[startRange.upperBound..<endRange.lowerBound])
    }

    @MainActor
    private func verifyFixture(
        _ fixture: CorpusFixture,
        modeName: String,
        policy: MarkdownDialectPolicy,
        expected: DialectExpectation
    ) throws {
        // 1. One-shot ParsedDocument across C FFI (MDParseOptions)
        let outcome = ParsedDocument.parseChecked(fixture.markdown, dialectPolicy: policy)
        guard case .parsed(let parsed) = outcome else {
            XCTFail("\(fixture.id) (\(modeName)) parseChecked rejected valid fixture")
            return
        }
        XCTAssertEqual(
            countSpans(parsed.spans),
            expected.spanKindCounts,
            "\(fixture.id) (\(modeName)) span_kind_counts mismatch"
        )
        XCTAssertEqual(
            countBlocks(parsed.blocks),
            expected.blockKindCounts,
            "\(fixture.id) (\(modeName)) block_kind_counts mismatch"
        )

        // 2. IncrementalDocument + edit replay parity
        let incremental = IncrementalDocument(text: fixture.markdown, dialectPolicy: policy)
        XCTAssertEqual(
            incremental.parsed,
            parsed,
            "\(fixture.id) (\(modeName)) initial IncrementalDocument diverged from ParsedDocument"
        )
        var currentText = fixture.markdown
        for (step, edit) in fixture.incrementalEdits.enumerated() {
            let range = NSRange(location: edit.utf16Start, length: edit.utf16Length)
            let mutable = NSMutableString(string: currentText)
            mutable.replaceCharacters(in: range, with: edit.replacement)
            currentText = mutable as String

            incremental.apply(range: range, replacement: edit.replacement, fullText: currentText)
            let reparsed = ParsedDocument.parse(currentText, dialectPolicy: policy)
            XCTAssertEqual(
                incremental.parsed,
                reparsed,
                "\(fixture.id) (\(modeName)) incremental edit \(step) diverged from full reparse"
            )
            XCTAssertEqual(
                incremental.rejectedEdits,
                0,
                "\(fixture.id) (\(modeName)) incremental edit \(step) was unexpectedly rejected"
            )
        }

        // 3. TextKit 2 MarkdownTextView layout invariants
        let view = MarkdownTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        view.dialectPolicy = policy
        XCTAssertTrue(
            view.setMarkdown(fixture.markdown),
            "\(fixture.id) (\(modeName)) MarkdownTextView rejected valid fixture"
        )
        XCTAssertEqual(view.markdown, fixture.markdown)
        XCTAssertEqual(
            countSpans(view.parsed.spans),
            expected.spanKindCounts,
            "\(fixture.id) (\(modeName)) MarkdownTextView span_kind_counts mismatch"
        )
        XCTAssertEqual(
            countBlocks(view.parsed.blocks),
            expected.blockKindCounts,
            "\(fixture.id) (\(modeName)) MarkdownTextView block_kind_counts mismatch"
        )
        let layoutManager = try XCTUnwrap(
            view.textLayoutManager,
            "\(fixture.id) (\(modeName)) MarkdownTextView must use TextKit 2"
        )
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        var fragmentCount = 0
        layoutManager.enumerateTextLayoutFragments(
            from: layoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            fragmentCount += 1
            XCTAssertTrue(
                fragment.layoutFragmentFrame.width.isFinite
                    && fragment.layoutFragmentFrame.height.isFinite,
                "\(fixture.id) (\(modeName)) layout fragment has non-finite bounds"
            )
            return true
        }
        XCTAssertGreaterThan(
            fragmentCount,
            0,
            "\(fixture.id) (\(modeName)) TextKit 2 produced zero layout fragments"
        )

        // 4. Standalone HTMLExporter (MDHTMLRenderOptions)
        let html = try HTMLExporter.render(
            markdown: fixture.markdown,
            title: fixture.id,
            dialectPolicy: policy,
            fileAccess: .none
        )
        let mainBody = extractMainBody(html)
        for needle in expected.htmlContains {
            XCTAssertTrue(
                mainBody.contains(needle),
                "\(fixture.id) (\(modeName)) HTML <main> missing `\(needle)`:\n\(mainBody)"
            )
        }
        for forbidden in expected.htmlExcludes {
            XCTAssertFalse(
                mainBody.contains(forbidden),
                "\(fixture.id) (\(modeName)) HTML <main> unexpectedly contained `\(forbidden)`:\n\(mainBody)"
            )
        }
    }

    @MainActor
    func testSharedSpecCorpusParityAcrossAllSurfaces() throws {
        XCTAssertTrue(MarkDevCore.isABICompatible, "Expected ABI version \(MarkDevCore.expectedABIVersion)")
        let fixtures = try loadCorpus()
        XCTAssertGreaterThanOrEqual(fixtures.count, 10)

        for fixture in fixtures {
            try verifyFixture(
                fixture,
                modeName: "strict_gfm",
                policy: .strictGFM,
                expected: fixture.strictGFM
            )
            try verifyFixture(
                fixture,
                modeName: "obsidian_vault",
                policy: .obsidianVault,
                expected: fixture.obsidianVault
            )
        }
    }

    @MainActor
    func testBoundedVaultAutoDetectionMatchesAcrossEditorPreviewAndExporters() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MarkDevAutoDetect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Place `.obsidian` on the parent directory only — a child folder must
        // never inherit Obsidian mode by walking above `vaultRoot`.
        let parentObsidian = root.appendingPathComponent(".obsidian", isDirectory: true)
        let plainChild = root.appendingPathComponent("PlainFolder", isDirectory: true)
        let obsidianVault = root.appendingPathComponent("Vault", isDirectory: true)
        let vaultMarker = obsidianVault.appendingPathComponent(".obsidian", isDirectory: true)
        for dir in [parentObsidian, plainChild, obsidianVault, vaultMarker] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        XCTAssertFalse(MarkDevCore.detectObsidianVault(vaultRoot: nil))
        XCTAssertFalse(MarkDevCore.detectObsidianVault(vaultRoot: plainChild))
        XCTAssertTrue(MarkDevCore.detectObsidianVault(vaultRoot: obsidianVault))
        XCTAssertFalse(
            MarkDevCore.detectObsidianVault(vaultRoot: obsidianVault, fileAccess: .none),
            "fileAccess: .none must never inspect the filesystem for .obsidian"
        )

        let source = "See [[Note]] and ==marked==.\n"

        // ParsedDocument & IncrementalDocument
        let plainParsed = ParsedDocument.parse(
            source, dialectPolicy: .autoDetectVault, vaultRoot: plainChild)
        XCTAssertFalse(plainParsed.spans.contains { $0.kind == .wikiLink })
        XCTAssertFalse(plainParsed.spans.contains { $0.kind == .highlight })

        let vaultParsed = ParsedDocument.parse(
            source, dialectPolicy: .autoDetectVault, vaultRoot: obsidianVault)
        XCTAssertTrue(vaultParsed.spans.contains { $0.kind == .wikiLink })
        XCTAssertTrue(vaultParsed.spans.contains { $0.kind == .highlight })

        let plainInc = IncrementalDocument(
            text: source, dialectPolicy: .autoDetectVault, vaultRoot: plainChild)
        XCTAssertEqual(plainInc.parsed, plainParsed)

        let vaultInc = IncrementalDocument(
            text: source, dialectPolicy: .autoDetectVault, vaultRoot: obsidianVault)
        XCTAssertEqual(vaultInc.parsed, vaultParsed)

        // MarkdownTextView & MarkdownPreviewController
        let editor = MarkdownTextView.make()
        editor.dialectPolicy = .autoDetectVault
        editor.vaultRoot = plainChild
        editor.setMarkdown(source)
        XCTAssertFalse(editor.parsed.spans.contains { $0.kind == .wikiLink })

        editor.vaultRoot = obsidianVault
        XCTAssertTrue(editor.parsed.spans.contains { $0.kind == .wikiLink })

        let preview = MarkdownPreviewController()
        preview.view.frame = NSRect(x: 0, y: 0, width: 520, height: 420)
        preview.show(source, directory: plainChild, vaultRoot: plainChild, dialectPolicy: .autoDetectVault)
        let previewTextView = try XCTUnwrap(preview.view.documentView as? MarkdownTextView)
        XCTAssertFalse(previewTextView.parsed.spans.contains { $0.kind == .wikiLink })

        preview.show(
            source, directory: obsidianVault, vaultRoot: obsidianVault, dialectPolicy: .autoDetectVault)
        XCTAssertTrue(previewTextView.parsed.spans.contains { $0.kind == .wikiLink })

        // HTMLExporter single-file render
        let plainHTML = try HTMLExporter.render(
            markdown: source, title: "Plain", vaultRoot: plainChild, dialectPolicy: .autoDetectVault)
        XCTAssertFalse(extractMainBody(plainHTML).contains("<mark>marked</mark>"))
        XCTAssertTrue(extractMainBody(plainHTML).contains("[[Note]]"))

        let vaultHTML = try HTMLExporter.render(
            markdown: source, title: "Vault", vaultRoot: obsidianVault, dialectPolicy: .autoDetectVault)
        XCTAssertTrue(extractMainBody(vaultHTML).contains("<mark>marked</mark>"))

        // HTMLExporter site export (AutoDetectVault, opted into)
        try Data(source.utf8).write(to: plainChild.appendingPathComponent("Index.md"))
        try Data("# Note".utf8).write(to: plainChild.appendingPathComponent("Note.md"))
        let plainSiteOut = root.appendingPathComponent("PlainSiteOut", isDirectory: true)
        _ = try HTMLExporter.exportVaultSite(
            vaultRoot: plainChild, to: plainSiteOut, dialectPolicy: .autoDetectVault)
        let plainSiteHTML = try String(
            contentsOf: plainSiteOut.appendingPathComponent("Index.html"), encoding: .utf8)
        XCTAssertFalse(extractMainBody(plainSiteHTML).contains("<mark>marked</mark>"))

        try Data(source.utf8).write(to: obsidianVault.appendingPathComponent("Index.md"))
        try Data("# Note".utf8).write(to: obsidianVault.appendingPathComponent("Note.md"))
        let vaultSiteOut = root.appendingPathComponent("VaultSiteOut", isDirectory: true)
        _ = try HTMLExporter.exportVaultSite(
            vaultRoot: obsidianVault, to: vaultSiteOut, dialectPolicy: .autoDetectVault)
        let vaultSiteHTML = try String(
            contentsOf: vaultSiteOut.appendingPathComponent("Index.html"), encoding: .utf8)
        XCTAssertTrue(extractMainBody(vaultSiteHTML).contains("<mark>marked</mark>"))
    }

    /// Auto-detection is opt-in. Every shipped surface renders a note as the
    /// Obsidian dialect by default — a folder of notes without `.obsidian`,
    /// and Quick Look, which never has a vault root at all, included — or a
    /// note's `[[links]]` read as literal brackets in one place and links in
    /// the next.
    @MainActor
    func testEverySurfaceDefaultsToTheObsidianDialectOutsideAVault() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevDialectDefault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = "See [[Note]] and ==marked==.\n"
        let note = root.appendingPathComponent("Index.md")
        try Data(source.utf8).write(to: note)
        try Data("# Note".utf8).write(to: root.appendingPathComponent("Note.md"))

        let preview = MarkdownPreviewController()
        preview.view.frame = NSRect(x: 0, y: 0, width: 520, height: 420)
        preview.show(source, directory: root)
        let previewText = try XCTUnwrap(preview.view.documentView as? MarkdownTextView)
        XCTAssertTrue(previewText.parsed.spans.contains { $0.kind == .wikiLink }, "preview show")
        try preview.load(contentsOf: note)
        XCTAssertTrue(previewText.parsed.spans.contains { $0.kind == .wikiLink }, "preview load")

        let html = try HTMLExporter.render(markdown: source, title: "Plain", vaultRoot: root)
        XCTAssertTrue(extractMainBody(html).contains("<mark>marked</mark>"), "HTML render")

        let site = root.appendingPathComponent("Site", isDirectory: true)
        _ = try HTMLExporter.exportVaultSite(vaultRoot: root, to: site)
        let page = try String(contentsOf: site.appendingPathComponent("Index.html"), encoding: .utf8)
        XCTAssertTrue(extractMainBody(page).contains("<mark>marked</mark>"), "site export")
    }

    /// The call sites that pass a policy explicitly are held to the same
    /// default: the workspace editor, the browser preview and Quick Look.
    func testShippedCallSitesDoNotOptIntoVaultAutoDetection() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // app
            .deletingLastPathComponent()  // repository
        for path in [
            "app/MarkDev/WorkspaceView.swift",
            "app/MarkDevQuickLook/PreviewViewController.swift",
            "app/MarkDevKit/Render/MarkdownPreview.swift",
            "app/MarkDevKit/Core/HTMLExporter.swift",
            "app/MarkDevKit/Editor/MarkdownEditorView.swift",
        ] {
            let text = try String(
                contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(
                text.contains("dialectPolicy: .autoDetectVault")
                    || text.contains("MarkdownDialectPolicy = .autoDetectVault"),
                "\(path) opts into vault auto-detection by default")
        }
    }

    /// Detection is a filesystem question, and a full reparse happens on the
    /// main actor for every structural keystroke. The editor resolves the
    /// policy when the root or the policy changes and keeps the answer, so a
    /// `.obsidian` folder appearing later is picked up when the root is set
    /// again — not by the next keystroke stat-ing the vault.
    @MainActor
    func testTheEditorResolvesVaultDetectionWhenTheRootChangesNotOnEveryReparse() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkDevDialectCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let editor = MarkdownTextView.make()
        editor.dialectPolicy = .autoDetectVault
        editor.vaultRoot = root
        XCTAssertTrue(editor.setMarkdown("See [[Note]].\n"))
        XCTAssertFalse(editor.parsed.spans.contains { $0.kind == .wikiLink })

        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".obsidian", isDirectory: true),
            withIntermediateDirectories: true)
        XCTAssertTrue(editor.setMarkdown("See [[Note]] again.\n"))
        XCTAssertFalse(
            editor.parsed.spans.contains { $0.kind == .wikiLink },
            "a full reparse re-ran vault detection instead of using the resolved dialect")

        editor.vaultRoot = nil
        editor.vaultRoot = root
        XCTAssertEqual(editor.resolvedSyntaxExtensions, .obsidianVault)
        XCTAssertTrue(editor.parsed.spans.contains { $0.kind == .wikiLink })
    }
}
