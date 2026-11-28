# Tasks: 002 - Workspace, Persistence and Isolation

## Phase 1: Save, Recovery and Close (Shipped)
- [x] [T-001] [US1] Admit bounded document I/O through an actor and reject superseded completions `app/MarkDevKit/Workspace/LocalDocumentIO.swift` `app/MarkDevKit/Workspace/WorkspaceIOLifecycle.swift` `app/Tests/WorkspaceIOResponsivenessContractTests.swift`
- [x] [T-002] [US1] Never mark a document clean while a newer edit exists, and cancel a blocked save on close `app/MarkDevKit/Workspace/Workspace.swift` `app/Tests/WorkspaceSaveConcurrencyTests.swift` tests: just test-app MarkDevKitTests/WorkspaceSaveConcurrencyTests
- [x] [T-003] [P] [US1] Journal save-transaction phases in a bounded two-copy store revalidated at startup `app/MarkDevKit/Workspace/RecoveryJournal.swift` `app/Tests/RecoveryJournalTests.swift`
- [x] [T-004] [P] [US1] Present close review that names what would be lost `app/MarkDevKit/Workspace/CloseReview.swift` `app/MarkDev/CloseReviewSheet.swift` `app/Tests/CloseReviewTests.swift` `app/Tests/CloseReviewUXContractTests.swift`

## Phase 2: Bounded and Secure File Access (Shipped)
- [x] [T-005] [US2] Open, stage and publish descriptor-relatively and refuse symlinks and special files `app/MarkDevKit/Workspace/SecureLocalFileSystem.swift` `app/Tests/SecureLocalFileSystemTests.swift` `app/Tests/SecureLocalFileReadTests.swift`
- [x] [T-006] [P] [US2] Read files through a bounded regular-file reader in the app and the extension `app/MarkDevKit/Core/BoundedRegularFileReader.swift` `app/MarkDevQuickLook/QuickLookFileReader.swift` `app/Tests/BoundedRegularFileReaderTests.swift` `app/Tests/QuickLookFileReaderTests.swift`
- [x] [T-007] [P] [US2] Buffer Launch Services file opens until a ready surface registers and reject remote authority `app/MarkDevKit/Workspace/DocumentInbox.swift` `app/MarkDevKit/Workspace/DocumentSurface.swift` `app/Tests/DocumentInboxTests.swift`
- [x] [T-008] [P] [US2] Trash vault files only through a verified target `app/Tests/SecureTrashTargetTests.swift` `app/MarkDevKit/Workspace/LocalFileIdentity.swift`

## Phase 3: Layout and Session (Shipped)
- [x] [T-009] [US3] Hold pane geometry in a pure value type with bounded decoding `app/MarkDevKit/Splits/SplitLayout.swift` `app/Tests/SplitLayoutTests.swift` `app/Tests/SessionSplitHardeningTests.swift`
- [x] [T-010] [P] [US3] Restore sessions with bounded JSON, skipping missing notes and untitled documents `app/MarkDevKit/Workspace/SessionState.swift` `app/Tests/SessionStateTests.swift`
- [x] [T-011] [P] [US3] Persist saved vaults and keep their layout stable `app/MarkDevKit/Vault/SavedVaultStore.swift` `app/Tests/SavedVaultStoreTests.swift` `app/Tests/SavedVaultLayoutTests.swift`

## Phase 4: Quick Look Isolation (Shipped)
- [x] [T-012] [US4] Compile a curated source subset under `MARKDEV_QUICKLOOK` in a sandboxed extension without SwiftTerm or MarkDevKit `project.yml` `app/MarkDevQuickLook/PreviewViewController.swift` `app/MarkDevQuickLook/MarkDevQuickLook.entitlements`
- [x] [T-013] [P] [US4] Check the installed extension registration by exact bundle identifier and path `tools/release/quicklook_registration.py` `tools/release/test_quicklook_registration.py` tests: just test-release
- [x] [T-014] [P] [US4] Verify the project contract and signing identity in release recipes `tools/release/project_contract.py` `tools/release/signing_identity.py` `tools/release/test_signing_identity.py`

## Phase 5: Harness and Diagnostics (Shipped)
- [x] [T-015] [US5] Decode `manvi run --json` events with clamped numbers and recognise refusals `app/MarkDevKit/Harness/HarnessEvent.swift` `app/Tests/HarnessTests.swift`
- [x] [T-016] [P] [US5] Bound the harness subprocess output, events and wall clock and locate the binary from a GUI `app/MarkDevKit/Harness/HarnessRun.swift` `app/MarkDevKit/Harness/HarnessLocator.swift` `app/MarkDevKit/Harness/HarnessSettings.swift`
- [x] [T-017] [P] [US6] Keep a bounded local diagnostics ring and export private, atomic support reports `app/MarkDevKit/Diagnostics/DiagnosticsCenter.swift` `app/MarkDevKit/Diagnostics/RotatingJSONLDiagnosticsSink.swift` `app/Tests/DiagnosticsPrivacyTests.swift` `app/Tests/DiagnosticsFileSinkTests.swift`

## Phase 6: Gates (Shipped)
- [x] [T-018] [US1] Gate editor keystroke and caret cost against budgets that fail on document-size growth `app/Tests/EditorPerformanceTests.swift` `docs/performance.md`
- [x] [T-019] [P] [US1] Wire the specification gate into the aggregate local check `justfile` `specs/README.md`

## Phase 7: Open Work Recorded in the Repository
- [ ] [T-020] [US1] Establish a Release-mode editor timing, blocked by the Xcode link failure documented for `ENABLE_TESTABILITY=YES` on Release (an ElkSwift symbol missing from the MarkDevKit link line) `docs/performance.md` `project.yml` `app/Tests/EditorPerformanceTests.swift`
- [ ] [T-021] [P] [US4] Record that a Developer ID signed and notarised build is registered and launched by Quick Look on a second Mac, using an `.mdx` file as the uncontested probe described in the repository notes `docs/troubleshooting.md` `docs/releasing.md` `tools/release/quicklook_registration.py`
