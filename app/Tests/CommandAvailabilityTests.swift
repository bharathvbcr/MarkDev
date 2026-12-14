//
//  CommandAvailabilityTests.swift
//  MarkDevKitTests
//
//  Every command renderer consumes one enablement contract.
//

import Foundation
import MarkDevKit
import XCTest

final class CommandAvailabilityTests: XCTestCase {
    private func availability(
        hasFocusedPane: Bool = true,
        paneCount: Int = 1,
        maximumPaneCount: Int = SplitLayout.maximumPanes,
        hasDocument: Bool = true,
        hasEditorSurface: Bool = true,
        isEditorEditable: Bool = true,
        hasAttachedWritingSurface: Bool = true,
        hasTextSelection: Bool = true,
        hasProofreadingMarks: Bool = true,
        canRevealHarnessTerminal: Bool = true,
        isPerformingDestructiveOperation: Bool = false,
        canSaveVault: Bool = false,
        hasVault: Bool = false,
        canRenameSelectedItem: Bool = false
    ) -> CommandAvailability {
        CommandAvailability(
            hasFocusedPane: hasFocusedPane,
            paneCount: paneCount,
            maximumPaneCount: maximumPaneCount,
            hasDocument: hasDocument,
            hasEditorSurface: hasEditorSurface,
            isEditorEditable: isEditorEditable,
            hasAttachedWritingSurface: hasAttachedWritingSurface,
            hasTextSelection: hasTextSelection,
            hasProofreadingMarks: hasProofreadingMarks,
            canRevealHarnessTerminal: canRevealHarnessTerminal,
            isPerformingDestructiveOperation: isPerformingDestructiveOperation,
            canSaveVault: canSaveVault,
            hasVault: hasVault,
            canRenameSelectedItem: canRenameSelectedItem)
    }

    func testSavingVaultsRequiresAnUnsavedOpenVaultAndViewingWorksWithoutADocument() {
        XCTAssertFalse(availability().allows(.saveVault))
        XCTAssertTrue(availability(hasDocument: false, canSaveVault: true).allows(.saveVault))
        XCTAssertTrue(availability(hasDocument: false).allows(.showSavedVaults))
        let busy = availability(isPerformingDestructiveOperation: true, canSaveVault: true)
        XCTAssertFalse(busy.allows(.saveVault))
        XCTAssertFalse(busy.allows(.showSavedVaults))
    }

    func testExportingAVaultSiteNeedsAVaultButNoDocument() {
        XCTAssertFalse(availability().allows(.exportVaultSite))
        XCTAssertTrue(availability(hasDocument: false, hasVault: true).allows(.exportVaultSite))
        XCTAssertFalse(
            availability(isPerformingDestructiveOperation: true, hasVault: true)
                .allows(.exportVaultSite))
    }

    func testVaultSearchAndReplaceRequireAnOpenVaultAndWaitForDestructiveOps() {
        XCTAssertFalse(availability().allows(.findInVault))
        XCTAssertFalse(availability().allows(.replaceInVault))
        XCTAssertFalse(availability().allows(.searchInVault("needle")))

        let withVault = availability(hasDocument: false, hasVault: true)
        XCTAssertTrue(withVault.allows(.findInVault))
        XCTAssertTrue(withVault.allows(.replaceInVault))
        XCTAssertTrue(withVault.allows(.searchInVault("needle")))

        let busy = availability(isPerformingDestructiveOperation: true, hasVault: true)
        XCTAssertFalse(busy.allows(.findInVault))
        XCTAssertFalse(busy.allows(.replaceInVault))
        XCTAssertFalse(busy.allows(.searchInVault("needle")))
    }

    func testExportStudioAndShareCommandsHonorDocumentAndVaultAuthority() {
        let docOnly = availability(hasDocument: true, hasVault: false)
        XCTAssertTrue(docOnly.allows(.exportStudio))
        XCTAssertTrue(docOnly.allows(.exportPDF))
        XCTAssertTrue(docOnly.allows(.copyAsRichText))
        XCTAssertTrue(docOnly.allows(.copyAsHTML))
        XCTAssertTrue(docOnly.allows(.shareDocument))

        let vaultOnly = availability(hasDocument: false, hasVault: true)
        XCTAssertTrue(vaultOnly.allows(.exportStudio))
        XCTAssertFalse(vaultOnly.allows(.exportPDF))
        XCTAssertFalse(vaultOnly.allows(.copyAsRichText))
        XCTAssertFalse(vaultOnly.allows(.copyAsHTML))
        XCTAssertFalse(vaultOnly.allows(.shareDocument))

        let neither = availability(hasDocument: false, hasVault: false)
        XCTAssertFalse(neither.allows(.exportStudio))
    }

    func testNoDocumentDisablesOnlyCommandsThatNeedDocumentAuthority() {
        let state = availability(hasDocument: false)

        for action in [
            CommandAction.save, .saveAs, .exportHTML, .previewInBrowser, .printDocument,
            .writingTools, .proofreadDocument, .clearProofreading, .analyzeNote, .askHarness,
        ] {
            XCTAssertFalse(state.allows(action), "\(action) requires a current document")
        }

        XCTAssertTrue(state.allows(.newDocument))
        XCTAssertTrue(state.allows(.openFile))
        XCTAssertTrue(state.allows(.toggleTerminal))
        XCTAssertTrue(state.allows(.moveTerminal))
        XCTAssertTrue(state.allows(.zoomIn), "zoom targets the mounted editor surface")
    }

    func testPaneActionsRespectSingleMaximumAndMissingPaneStates() {
        let onePane = availability(paneCount: 1)
        XCTAssertTrue(onePane.allows(.splitRight))
        XCTAssertTrue(onePane.allows(.splitDown))
        XCTAssertFalse(onePane.allows(.closePane))
        XCTAssertFalse(onePane.allows(.focusNextPane))
        XCTAssertFalse(onePane.allows(.focusPreviousPane))

        let twoPanes = availability(paneCount: 2)
        XCTAssertTrue(twoPanes.allows(.splitRight))
        XCTAssertTrue(twoPanes.allows(.closePane))
        XCTAssertTrue(twoPanes.allows(.focusNextPane))
        XCTAssertTrue(twoPanes.allows(.focusPreviousPane))

        let full = availability(paneCount: 4, maximumPaneCount: 4)
        XCTAssertFalse(full.allows(.splitRight))
        XCTAssertFalse(full.allows(.splitDown))
        XCTAssertTrue(full.allows(.closePane))

        let missing = availability(hasFocusedPane: false, paneCount: 2)
        XCTAssertFalse(missing.allows(.newDocument))
        XCTAssertFalse(missing.allows(.splitRight))
        XCTAssertFalse(missing.allows(.closePane))
        XCTAssertFalse(missing.allows(.focusNextPane))
    }

    func testEditorAndWritingActionsRequireTheirExactSurfaceAuthority() {
        let noEditor = availability(
            hasEditorSurface: false,
            hasAttachedWritingSurface: false,
            hasTextSelection: false,
            hasProofreadingMarks: false)
        for action in [
            CommandAction.zoomIn, .zoomOut, .resetZoom, .printDocument,
            .writingTools, .proofreadDocument, .clearProofreading, .analyzeNote, .askHarness,
        ] {
            XCTAssertFalse(noEditor.allows(action), "\(action) cannot target a missing editor")
        }

        let mountedButNotAttached = availability(
            hasAttachedWritingSurface: false,
            hasTextSelection: true,
            hasProofreadingMarks: true)
        XCTAssertTrue(mountedButNotAttached.allows(.zoomIn))
        XCTAssertTrue(mountedButNotAttached.allows(.printDocument))
        XCTAssertFalse(mountedButNotAttached.allows(.writingTools))
        XCTAssertFalse(mountedButNotAttached.allows(.proofreadDocument))
        XCTAssertFalse(mountedButNotAttached.allows(.clearProofreading))

        let caretOnly = availability(
            hasTextSelection: false,
            hasProofreadingMarks: false)
        XCTAssertTrue(
            caretOnly.allows(.writingTools),
            "the attached panel opens to explain why a selection is required")
        XCTAssertTrue(caretOnly.allows(.proofreadDocument))
        XCTAssertFalse(caretOnly.allows(.clearProofreading))

        let selectedWithMarks = availability(
            hasTextSelection: true,
            hasProofreadingMarks: true)
        XCTAssertTrue(selectedWithMarks.allows(.writingTools))
        XCTAssertTrue(selectedWithMarks.allows(.clearProofreading))
    }

    func testHarnessTerminalNeedsBothDiscoveryAndTerminalCapacityOrReuse() {
        XCTAssertFalse(
            availability(canRevealHarnessTerminal: false).allows(.openHarnessTerminal))
        XCTAssertTrue(
            availability(canRevealHarnessTerminal: true).allows(.openHarnessTerminal))

        // Ordinary terminal visibility and placement do not need MANVI.
        let unavailableHarness = availability(canRevealHarnessTerminal: false)
        XCTAssertTrue(unavailableHarness.allows(.toggleTerminal))
        XCTAssertTrue(unavailableHarness.allows(.moveTerminal))
        XCTAssertTrue(unavailableHarness.allows(.askHarness))
    }

    func testCloseTabNewFolderAndRenameSelectedItemEnforceTheirAuthority() {
        XCTAssertTrue(availability(hasFocusedPane: true, hasDocument: false).allows(.closeTab))
        XCTAssertFalse(availability(hasFocusedPane: false).allows(.closeTab))

        XCTAssertFalse(availability(hasVault: false).allows(.newFolder))
        XCTAssertTrue(availability(hasDocument: false, hasVault: true).allows(.newFolder))

        XCTAssertFalse(availability(hasVault: false, canRenameSelectedItem: true).allows(.renameSelectedItem))
        XCTAssertFalse(availability(hasVault: true, canRenameSelectedItem: false).allows(.renameSelectedItem))
        XCTAssertTrue(availability(hasDocument: false, hasVault: true, canRenameSelectedItem: true).allows(.renameSelectedItem))
    }

    func testDestructiveOperationRejectsEveryWorkspaceActionAndPaletteFile() {
        let state = availability(
            isPerformingDestructiveOperation: true,
            hasVault: true,
            canRenameSelectedItem: true)
        for action in [
            CommandAction.newDocument, .newFolder, .renameSelectedItem, .openFile, .openVault,
            .saveVault, .showSavedVaults, .save, .saveAs, .closeTab,
            .toggleCommandPalette, .toggleSidebar, .toggleInspector, .toggleTerminal,
            .toggleGraph, .splitRight, .splitDown, .closePane, .focusNextPane,
            .focusPreviousPane, .setMode(.source), .writingTools, .proofreadDocument,
            .clearProofreading, .analyzeNote, .askHarness, .openHarnessTerminal,
            .moveTerminal, .zoomIn, .zoomOut, .resetZoom, .exportHTML, .previewInBrowser,
            .exportVaultSite, .findInVault, .replaceInVault, .printDocument, .showWelcome,
        ] {
            XCTAssertFalse(state.allows(action), "\(action) must wait for the operation")
        }

        XCTAssertTrue(state.allows(.newWindow), "another window is process-scoped")
        XCTAssertFalse(state.allows(.file(URL(fileURLWithPath: "/tmp/note.md"))))
        XCTAssertFalse(
            state.allows(.searchResult(URL(fileURLWithPath: "/tmp/note.md"), line: 1)))
    }

    func testFormatActionsRequireDocumentMountedSurfaceAndEditableMode() {
        let editable = availability(
            hasDocument: true, hasEditorSurface: true, isEditorEditable: true)
        let readingMode = availability(
            hasDocument: true, hasEditorSurface: true, isEditorEditable: false)
        let noDocument = availability(
            hasDocument: false, hasEditorSurface: true, isEditorEditable: true)
        let noSurface = availability(
            hasDocument: true, hasEditorSurface: false, isEditorEditable: true)
        let busy = availability(
            hasDocument: true, hasEditorSurface: true, isEditorEditable: true,
            isPerformingDestructiveOperation: true)

        for formatAction in MarkdownFormatAction.allCases {
            let action = CommandAction.format(formatAction)
            XCTAssertTrue(editable.allows(action), "\(formatAction) should be enabled when editable")
            XCTAssertFalse(
                readingMode.allows(action),
                "\(formatAction) must be disabled in Reading mode")
            XCTAssertFalse(
                noDocument.allows(action),
                "\(formatAction) must be disabled without a document")
            XCTAssertFalse(
                noSurface.allows(action),
                "\(formatAction) must be disabled without a mounted editor surface")
            XCTAssertFalse(
                busy.allows(action),
                "\(formatAction) must be disabled during destructive operations")
        }
    }
}

/// Source contracts pin the integration points that existed independently
/// before this fix. The pure tests above prove policy; these prove that every
/// command surface actually asks it.
final class CommandAvailabilitySourceContractTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(
            contentsOf: repositoryRoot.appendingPathComponent(path),
            encoding: .utf8)
    }

    func testMenusPalettePaneChromeAndDispatchUseCanonicalAvailability() throws {
        let menu = try source("app/MarkDev/WorkspaceCommands.swift")
        let palette = try source("app/MarkDevKit/Workspace/CommandPalette.swift")
        let pane = try source("app/MarkDevKit/Workspace/PaneTabBar.swift")
        let workspace = try source("app/MarkDev/WorkspaceView.swift")

        XCTAssertTrue(menu.contains("handler?.availability.allows(action) != true"))
        XCTAssertTrue(palette.contains("commands.filter { availability.allows($0.kind) }"))
        XCTAssertTrue(pane.contains("availability.allows(.closePane)"))
        XCTAssertTrue(pane.contains(".disabled(!isEnabled)"))
        XCTAssertTrue(workspace.contains("availability: commandAvailability"))
        XCTAssertTrue(workspace.contains("guard commandAvailability.allows(command.kind)"))
        XCTAssertTrue(workspace.contains("guard commandAvailability.allows(action)"))
    }
}
