//
//  WelcomeOnboardingTests.swift
//  MarkDevKitTests
//
//  Contracts for first-run welcome presentation, starter vault installation,
//  and in-memory sample note exploration.
//

import Foundation
import XCTest

@testable import MarkDevKit

final class WelcomeOnboardingTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // repository
    }

    private var bundledStarterVaultURL: URL {
        repositoryRoot.appendingPathComponent("app/StarterVault", isDirectory: true)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MarkDevWelcomeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "dev.markdev.tests.welcome.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return defaults
    }

    // MARK: - First-launch gating

    func testCleanFirstLaunchPresentsWelcomeOnceAndNeverOnSecondWindow() {
        let defaults = makeIsolatedDefaults()

        XCTAssertFalse(WelcomeOnboardingStore.hasSeen(defaults: defaults))
        XCTAssertTrue(
            WelcomeOnboardingStore.evaluateFirstLaunch(
                restoredSession: false,
                hasPendingInboxDocuments: false,
                defaults: defaults))
        XCTAssertTrue(WelcomeOnboardingStore.hasSeen(defaults: defaults))

        // Opening a second window or relaunching must never auto-present again.
        XCTAssertFalse(
            WelcomeOnboardingStore.evaluateFirstLaunch(
                restoredSession: false,
                hasPendingInboxDocuments: false,
                defaults: defaults))
    }

    func testRestoredSessionSuppressesWelcomeAndMarksSeen() {
        let defaults = makeIsolatedDefaults()

        XCTAssertFalse(
            WelcomeOnboardingStore.evaluateFirstLaunch(
                restoredSession: true,
                hasPendingInboxDocuments: false,
                defaults: defaults))
        XCTAssertTrue(WelcomeOnboardingStore.hasSeen(defaults: defaults))
    }

    func testPendingInboxFileSuppressesWelcomeAndMarksSeen() {
        let defaults = makeIsolatedDefaults()

        XCTAssertFalse(
            WelcomeOnboardingStore.evaluateFirstLaunch(
                restoredSession: false,
                hasPendingInboxDocuments: true,
                defaults: defaults))
        XCTAssertTrue(WelcomeOnboardingStore.hasSeen(defaults: defaults))
    }

    // MARK: - Transient presentation arbitration

    func testWelcomePresentationSharesArbitrationAndRestoresFocus() throws {
        let pane = PaneID()
        var coordinator = TransientPresentationCoordinator()

        let result = coordinator.present(.welcome, restoringFocusTo: pane)
        guard case .presented(let welcomeGeneration) = result else {
            return XCTFail("expected .welcome to present, got \(result)")
        }
        XCTAssertEqual(coordinator.active?.presentation, .welcome)
        XCTAssertTrue(coordinator.hidesWorkspaceAccessibility)

        // Dismissing restores focus to the active editor pane.
        guard case .restoreFocus(let intent) = coordinator.dismiss(welcomeGeneration) else {
            return XCTFail("dismissing .welcome must produce a focus restoration intent")
        }
        XCTAssertEqual(intent.pane, pane)
        XCTAssertTrue(coordinator.consumeFocusRestoration(intent))
    }

    func testProtectedPresentationsPreemptWelcomeAndErrorsNeverOverlap() {
        let pane = PaneID()
        var coordinator = TransientPresentationCoordinator()

        _ = coordinator.present(.welcome, restoringFocusTo: pane)
        let errorResult = coordinator.presentError("Copy failed", restoringFocusTo: pane)
        guard case .replaced = errorResult else {
            return XCTFail("errors must preempt the welcome overlay cleanly, got \(errorResult)")
        }
        XCTAssertEqual(coordinator.errorMessage, "Copy failed")

        // A welcome request while an error or close review is active is refused.
        XCTAssertEqual(coordinator.present(.welcome, restoringFocusTo: pane), .refused)
    }

    // MARK: - Starter vault installer

    func testInstallCopiesAllFourStarterNotesAndNeverOverwritesExistingFolder() throws {
        let parent = try makeTempDirectory()
        let installed = try StarterVaultInstaller.install(
            from: bundledStarterVaultURL,
            into: parent)

        XCTAssertEqual(installed.vaultRoot.lastPathComponent, StarterVaultInstaller.folderName)
        XCTAssertEqual(installed.welcomeURL.lastPathComponent, StarterVaultInstaller.welcomeFilename)

        for filename in StarterVaultInstaller.expectedFilenames {
            let fileURL = installed.vaultRoot.appendingPathComponent(filename)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: fileURL.path),
                "expected \(filename) to be copied into the starter vault")
        }

        // Write a marker into the existing starter vault and verify a second install refuses without clobbering.
        let markerURL = installed.vaultRoot.appendingPathComponent("UserNote.md")
        try "keep me".write(to: markerURL, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(
            try StarterVaultInstaller.install(from: bundledStarterVaultURL, into: parent)
        ) { error in
            XCTAssertEqual(error as? WorkspaceError, .destinationExists(installed.vaultRoot))
            let message = WorkspaceIOFailure.presentation(
                error,
                operation: .createStarterVault,
                item: installed.vaultRoot)
            XCTAssertEqual(message, "MarkDev Starter Vault already exists.")
        }
        XCTAssertEqual(try String(contentsOf: markerURL, encoding: .utf8), "keep me")
    }

    func testInstallRefusesExistingFileOrSymlinkAtDestination() throws {
        let parent = try makeTempDirectory()
        let collision = parent.appendingPathComponent(StarterVaultInstaller.folderName)
        try "existing".write(to: collision, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(
            try StarterVaultInstaller.install(from: bundledStarterVaultURL, into: parent)
        ) { error in
            XCTAssertEqual(error as? WorkspaceError, .destinationExists(collision))
        }
        XCTAssertEqual(try String(contentsOf: collision, encoding: .utf8), "existing")
    }

    func testBundledStarterVaultContainsWikilinksMathAndMermaidDiagrams() throws {
        let welcome = try StarterVaultInstaller.loadSampleNote(from: bundledStarterVaultURL)
        XCTAssertTrue(welcome.contains("[[Math and Diagrams]]"))
        XCTAssertTrue(welcome.contains("[[Linking Notes]]"))
        XCTAssertTrue(welcome.contains("[[Shortcuts]]"))

        let mathAndDiagrams = try String(
            contentsOf: bundledStarterVaultURL.appendingPathComponent("Math and Diagrams.md"),
            encoding: .utf8)
        XCTAssertTrue(mathAndDiagrams.contains("[[Welcome]]"))
        XCTAssertTrue(mathAndDiagrams.contains("$$"))
        XCTAssertTrue(mathAndDiagrams.contains("```mermaid"))

        let linking = try String(
            contentsOf: bundledStarterVaultURL.appendingPathComponent("Linking Notes.md"),
            encoding: .utf8)
        XCTAssertTrue(linking.contains("[[Welcome]]"))
        XCTAssertTrue(linking.contains("[[Math and Diagrams#Diagrams]]"))

        let shortcuts = try String(
            contentsOf: bundledStarterVaultURL.appendingPathComponent("Shortcuts.md"),
            encoding: .utf8)
        XCTAssertTrue(shortcuts.contains("[[Welcome]]"))
        XCTAssertTrue(shortcuts.contains("⌥⌘G"))
    }

    /// The resources the app actually ships, resolved the way the app resolves
    /// them — not the repository copy the tests above read. A starter vault
    /// that is missing from the built bundle fails here rather than as a
    /// disabled button on a reader's first launch.
    func testStarterVaultResolvesFromTheBuiltMarkDevKitBundle() throws {
        let kitBundle = Bundle(for: Workspace.self)
        let shipped = try XCTUnwrap(
            StarterVaultInstaller.bundledSourceDirectory(in: kitBundle),
            "StarterVault must be a resource of MarkDevKit.framework")
        XCTAssertTrue(shipped.path.hasPrefix(kitBundle.bundlePath))

        // The default lookup — the one WorkspaceView calls — is the same bundle.
        XCTAssertEqual(
            StarterVaultInstaller.bundledSourceDirectory()?.standardizedFileURL,
            shipped.standardizedFileURL)

        for filename in StarterVaultInstaller.expectedFilenames {
            let shippedNote = try String(
                contentsOf: shipped.appendingPathComponent(filename), encoding: .utf8)
            let sourceNote = try String(
                contentsOf: bundledStarterVaultURL.appendingPathComponent(filename),
                encoding: .utf8)
            XCTAssertEqual(shippedNote, sourceNote, "\(filename) shipped differs from source")
        }

        let parent = try makeTempDirectory()
        let installed = try StarterVaultInstaller.install(from: shipped, into: parent)
        XCTAssertEqual(
            try StarterVaultInstaller.loadSampleNote(from: shipped),
            try String(contentsOf: installed.welcomeURL, encoding: .utf8))
    }

    // MARK: - In-memory sample note

    @MainActor
    func testOpenUntitledDocumentReplacesPristineTabAndPreservesExistingTabs() throws {
        let sample = try StarterVaultInstaller.loadSampleNote(from: bundledStarterVaultURL)
        let workspace = Workspace()
        let pane = workspace.focusedPane

        // First launch has a single pristine untitled tab: replace it cleanly.
        let sampleID = workspace.openUntitledDocument(
            title: StarterVaultInstaller.welcomeFilename,
            text: sample,
            in: pane)
        XCTAssertNotNil(sampleID)
        XCTAssertEqual(workspace.state(for: pane).documents.count, 1)
        let doc = try XCTUnwrap(workspace.document(in: pane))
        XCTAssertNil(doc.url)
        XCTAssertEqual(doc.title, "Welcome.md")
        XCTAssertFalse(doc.hasUnsavedChanges)
        XCTAssertEqual(doc.text, sample)

        // When non-pristine tabs already exist, opening another untitled sample appends without replacing.
        let secondID = workspace.openUntitledDocument(
            title: StarterVaultInstaller.welcomeFilename,
            text: sample,
            in: pane)
        XCTAssertNotNil(secondID)
        XCTAssertEqual(workspace.state(for: pane).documents.count, 2)
    }

    @MainActor
    func testOpenUntitledDocumentRefusesTextBeyondTheEditingLimit() throws {
        let workspace = Workspace()
        let pane = workspace.focusedPane
        let before = workspace.state(for: pane).documents.map(\.id)

        let oversized = String(
            repeating: "a",
            count: MarkdownReadLimits.maximumDocumentBytes + 1)
        XCTAssertNil(MarkdownReadLimits.acceptedDocumentByteCount(oversized))

        let refused = workspace.openUntitledDocument(
            title: StarterVaultInstaller.welcomeFilename,
            text: oversized,
            in: pane)
        // Compared by identity: printing a 16 MiB document in a failure
        // message is enough to wedge the test runner.
        XCTAssertNil(refused, "text past the editing limit must not open as a tab")
        XCTAssertEqual(workspace.state(for: pane).documents.map(\.id), before)

        // Exactly at the limit is still accepted.
        let atLimit = String(repeating: "a", count: MarkdownReadLimits.maximumDocumentBytes)
        XCTAssertNotNil(
            workspace.openUntitledDocument(title: nil, text: atLimit, in: pane))
    }

    // MARK: - Source contracts

    func testWelcomeSheetMenuAndProjectResourceContracts() throws {
        let commands = try String(
            contentsOf: repositoryRoot.appendingPathComponent("app/MarkDev/WorkspaceCommands.swift"),
            encoding: .utf8)
        XCTAssertTrue(commands.contains("actionButton(\"Welcome to MarkDev\", action: .showWelcome)"))

        let workspaceView = try String(
            contentsOf: repositoryRoot.appendingPathComponent("app/MarkDev/WorkspaceView.swift"),
            encoding: .utf8)
        XCTAssertTrue(workspaceView.contains("WelcomeOnboardingStore.evaluateFirstLaunch"))
        XCTAssertTrue(workspaceView.contains("kind: .action(.showWelcome)"))
        XCTAssertTrue(workspaceView.contains("case .showWelcome:"))

        let welcomeView = try String(
            contentsOf: repositoryRoot.appendingPathComponent("app/MarkDev/WelcomeSheetView.swift"),
            encoding: .utf8)
        XCTAssertTrue(welcomeView.contains("accessibilityReduceMotion"))
        XCTAssertTrue(welcomeView.contains("welcome.action.open-vault"))
        XCTAssertTrue(welcomeView.contains("welcome.action.create-starter-vault"))
        XCTAssertTrue(welcomeView.contains("welcome.action.explore-sample-note"))
        XCTAssertTrue(welcomeView.contains("welcome.action.start-blank-note"))

        let project = try String(
            contentsOf: repositoryRoot.appendingPathComponent("project.yml"),
            encoding: .utf8)
        XCTAssertTrue(project.contains("- path: app/StarterVault"))
    }
}
