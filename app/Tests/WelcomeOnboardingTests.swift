//
//  WelcomeOnboardingTests.swift
//  MarkDevKitTests
//
//  Bundled welcome note, one-time first-launch onboarding, and untitled close semantics.
//

import Foundation
import XCTest

@testable import MarkDevKit

final class WelcomeOnboardingTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func makeDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "markdev.welcome.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    // MARK: - Bundled Welcome.md

    func testBundledWelcomeGuideExistsIsConciseAndDemonstratesCoreCapabilities() throws {
        let markdown = try XCTUnwrap(
            WelcomeGuide.loadMarkdown(),
            "Welcome.md must be bundled as a resource")

        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertLessThan(lines.count, 120, "Welcome.md must stay concise (under 120 lines)")

        let parsed = ParsedDocument.parse(markdown)
        let headings = DocumentOutline.headings(in: parsed, text: markdown)
        XCTAssertEqual(
            headings.map(\.text),
            [
                "Welcome to MarkDev",
                "Live Preview",
                "Math and Diagrams",
                "Essential Shortcuts",
            ])

        XCTAssertTrue(
            parsed.blocks.contains { $0.kind == .mathBlock },
            "Welcome.md must include a SwiftMath LaTeX display equation")
        XCTAssertTrue(
            parsed.blocks.contains { $0.kind == .codeBlock } && markdown.contains("```mermaid"),
            "Welcome.md must include a BeautifulMermaid flowchart")
        XCTAssertTrue(
            parsed.blocks.contains { $0.kind == .table },
            "Welcome.md must include a Markdown shortcuts table")

        for shortcut in ["⌘K", "⇧⌘O", "⌃1", "⌃2", "⌃3"] {
            XCTAssertTrue(
                markdown.contains(shortcut),
                "Welcome.md must document shortcut \(shortcut)")
        }
    }

    // MARK: - FirstLaunchOnboarding

    func testColdFirstLaunchOpensWelcomeNoteAndCollapsesSidebarOnce() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let onboarding = FirstLaunchOnboarding()
        let firstWindow = onboarding.claimIfEligible(
            defaults: defaults,
            hasRestoredSession: false,
            hasQueuedInboxDocuments: false)
        XCTAssertEqual(
            firstWindow,
            FirstLaunchOutcome(shouldOpenWelcomeGuide: true, shouldCollapseSidebar: true))
        XCTAssertTrue(defaults.bool(forKey: FirstLaunchOnboarding.Key.completed))

        // Second window in the same process must not repeat onboarding.
        let secondWindow = onboarding.claimIfEligible(
            defaults: defaults,
            hasRestoredSession: false,
            hasQueuedInboxDocuments: false)
        XCTAssertEqual(secondWindow, .none)

        // Subsequent launch in a fresh process must also skip onboarding.
        let relaunched = FirstLaunchOnboarding().claimIfEligible(
            defaults: defaults,
            hasRestoredSession: false,
            hasQueuedInboxDocuments: false)
        XCTAssertEqual(relaunched, .none)
    }

    func testFinderLaunchWithQueuedDocumentSkipsWelcomeNote() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let outcome = FirstLaunchOnboarding().claimIfEligible(
            defaults: defaults,
            hasRestoredSession: false,
            hasQueuedInboxDocuments: true)
        XCTAssertEqual(outcome, .none)
        XCTAssertTrue(defaults.bool(forKey: FirstLaunchOnboarding.Key.completed))
    }

    func testExistingUserWithSessionOrSidebarPreferenceSkipsOnboarding() throws {
        let (sessionDefaults, sessionSuite) = try makeDefaults()
        defer { sessionDefaults.removePersistentDomain(forName: sessionSuite) }
        sessionDefaults.set(Data("{}".utf8), forKey: SessionStore.key)

        XCTAssertEqual(
            FirstLaunchOnboarding().claimIfEligible(
                defaults: sessionDefaults,
                hasRestoredSession: false,
                hasQueuedInboxDocuments: false),
            .none)

        let (sidebarDefaults, sidebarSuite) = try makeDefaults()
        defer { sidebarDefaults.removePersistentDomain(forName: sidebarSuite) }
        sidebarDefaults.set(true, forKey: FirstLaunchOnboarding.Key.showSidebar)

        XCTAssertEqual(
            FirstLaunchOnboarding().claimIfEligible(
                defaults: sidebarDefaults,
                hasRestoredSession: false,
                hasQueuedInboxDocuments: false),
            .none)
    }

    // MARK: - Workspace untitled welcome document semantics

    @MainActor
    func testUntitledWelcomeNoteRequiresNoCloseReviewUntilEdited() throws {
        let markdown = try XCTUnwrap(WelcomeGuide.loadMarkdown())
        let workspace = Workspace(
            documentIO: LocalDocumentIO(),
            transactionRegistry: ProcessFileTransactionRegistry())

        let id = try XCTUnwrap(
            workspace.openUntitled(
                text: markdown,
                title: WelcomeGuide.documentTitle,
                in: workspace.focusedPane))

        let paneState = workspace.state(for: workspace.focusedPane)
        XCTAssertEqual(paneState.documents.count, 1, "should replace the initial pristine empty tab")

        let doc = try XCTUnwrap(workspace.document(in: workspace.focusedPane))
        XCTAssertEqual(doc.id, id)
        XCTAssertNil(doc.url)
        XCTAssertEqual(doc.title, WelcomeGuide.documentTitle)
        XCTAssertFalse(doc.hasUnsavedChanges)
        XCTAssertFalse(doc.requiresCloseReview)
        XCTAssertTrue(workspace.documentsWithUnsavedChanges.isEmpty)
        XCTAssertTrue(workspace.documentsRequiringCloseReview.isEmpty)
        XCTAssertFalse(
            workspace.requiresConfirmationBeforeClosing(id, in: workspace.focusedPane))

        // Untitled welcome notes must not be written into session snapshots.
        XCTAssertTrue(workspace.snapshot().panes.allSatisfy(\.documents.isEmpty))

        // Reopening the welcome guide adds a fresh untitled tab in the active pane.
        let secondID = try XCTUnwrap(
            workspace.openUntitled(
                text: markdown,
                title: WelcomeGuide.documentTitle,
                in: workspace.focusedPane))
        XCTAssertNotEqual(secondID, id)
        XCTAssertEqual(workspace.state(for: workspace.focusedPane).documents.count, 2)

        // Editing marks the welcome note dirty and enables close review / Save As.
        XCTAssertTrue(workspace.updateText(markdown + "\nEdited", in: workspace.focusedPane))
        let edited = try XCTUnwrap(workspace.document(in: workspace.focusedPane))
        XCTAssertEqual(edited.id, secondID)
        XCTAssertNil(edited.url)
        XCTAssertTrue(edited.hasUnsavedChanges)
        XCTAssertTrue(edited.requiresCloseReview)
        XCTAssertTrue(
            workspace.requiresConfirmationBeforeClosing(secondID, in: workspace.focusedPane))
    }

    // MARK: - Source contracts

    func testHelpMenuCommandPaletteAndProjectBundleWireWelcomeGuide() throws {
        let commands = try String(
            contentsOf: repositoryRoot.appendingPathComponent("app/MarkDev/WorkspaceCommands.swift"),
            encoding: .utf8)
        let workspaceView = try String(
            contentsOf: repositoryRoot.appendingPathComponent("app/MarkDev/WorkspaceView.swift"),
            encoding: .utf8)
        let projectYml = try String(
            contentsOf: repositoryRoot.appendingPathComponent("project.yml"),
            encoding: .utf8)

        XCTAssertTrue(commands.contains("actionButton(\"Welcome Guide\", action: .openWelcomeGuide)"))
        XCTAssertTrue(workspaceView.contains("title: \"Open Welcome Guide\""))
        XCTAssertTrue(workspaceView.contains("kind: .action(.openWelcomeGuide)"))
        XCTAssertTrue(projectYml.contains("- path: app/Welcome.md"))
    }
}
