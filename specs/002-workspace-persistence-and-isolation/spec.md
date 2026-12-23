# Feature: 002 - Workspace, Persistence and Isolation

**Status**: Active Specification | **Canonical Owner**: MarkDev (`app/`) | **Implementation State**: Shipped as app version 0.0.5 (build 11); 1.2.0 (build 12 in `project.yml`) is prepared and not published; Quick Look delivery on another Mac and Release-mode editor performance are explicitly not established.

## 1. Problem Statement & Motivation

The Swift side of MarkDev (`app/MarkDevKit`, `app/MarkDev`, `app/MarkDevQuickLook`) is where a reader's real files are opened, edited and saved, where an optional agent harness is spawned, and where a sandboxed preview extension runs. The failure modes it must prevent are:

- Losing or silently corrupting a note: a save that is reported clean while a newer edit exists, a publish that is half-done after a crash, or a recovery state that is trusted without being revalidated.
- A document, session or layout file that is unbounded or attacker-shaped (symlinks, FIFOs, remote authority, oversized JSON) being read on launch.
- The Finder preview extension inheriting editor mutation, terminal, diagnostics or network surfaces it does not need.
- An optional agent run (MANVI) hanging the window, flooding memory, or showing a refused write as completed.
- Diagnostics or support exports leaking secrets, paths or URL credentials.

This specification describes those subsystems as they ship, and what the repository itself says is unverified. The Rust engine they call is in `specs/001-rust-core-engine`.

## 2. User Stories & Acceptance Scenarios

### US1: A save never loses an edit or lies about durability (Priority: P1)

As a writer, I can keep typing during a save and close or crash at any moment, and the editor never marks a document clean while text newer than the saved snapshot exists, and never silently treats an uncertain publish as success.

**Acceptance Scenarios**:
- **Scenario 1: An edit during a save survives**
  - **Given** a save in flight and a keystroke made while it runs
  - **When** the save completes
  - **Then** the saved snapshot is persisted and the newer edit is not cleared (`testEditDuringSavePersistsSnapshotWithoutClearingNewerEdit`, `testEditGenerationPreventsFalseCleanWhenTextReturnsToSavedSnapshot` in `app/Tests/WorkspaceSaveConcurrencyTests.swift`).
- **Scenario 2: Close during a blocked save cancels before publication**
  - **Given** a save blocked before it publishes
  - **When** the document is closed
  - **Then** the save is cancelled and the document is not resurrected (`testCloseDuringBlockedSaveCancelsBeforePublicationAndNeverResurrectsDocument`).
- **Scenario 3: Recovery state is an observation, revalidated before use**
  - **Given** a journal written by an earlier process, including a corrupt or divergent copy
  - **When** the app starts
  - **Then** retained authority is rechecked against the filesystem and ambiguous state requires review rather than permitting ordinary saves (`RecoveryJournalTests`, for example `testRetainedRecoveryAuthoritySurvivesFreshProcessStateViaJournal`; the design is described in `docs/architecture.md` section 5).
- **Scenario 4: Close review names what would be lost**
  - **Given** an edited document, or one whose durability is unconfirmed
  - **When** the window is closed
  - **Then** the sheet offers save, close anyway and cancel for edits, and retry or rewrite for durability-only cases without claiming edits are lost (`testEditedDocumentOffersSaveCloseAnywayAndCancel`, `testDurabilityOnlyDocumentOffersRetryAndRewriteWithoutClaimingEditsAreLost` in `app/Tests/CloseReviewTests.swift`).

### US2: Files are read through bounded, symlink-refusing readers (Priority: P1)

As a reader opening a file, folder or session, I get a refusal rather than a hang or an escape when the target is a symlink, a FIFO, a directory, a remote authority or over its size limit.

**Acceptance Scenarios**:
- **Scenario 1: Exact limit accepted, limit plus one refused**
  - **Given** a file of exactly the read limit and one of limit plus one byte
  - **When** each is read by the Quick Look reader
  - **Then** the first is read and the second refused, and invalid limits fail before the path is opened (`testExactLimitIsAcceptedAndLimitPlusOneIsRefused`, `testInvalidLimitsFailBeforeOpeningThePath` in `app/Tests/QuickLookFileReaderTests.swift`).
- **Scenario 2: Symlinks and special files are refused without reading**
  - **Given** a leaf or intermediate symlink, a FIFO or a directory
  - **When** it is opened
  - **Then** it is refused (`testLeafAndIntermediateSymlinksAreRefused`, `testFIFOAndDirectoryAreRefusedWithoutReading`; `app/Tests/SecureLocalFileReadTests.swift`, `app/Tests/SecureLocalFileSystemTests.swift`).
- **Scenario 3: Remote authority is rejected before it can be normalised away**
  - **Given** a file URL carrying a remote authority
  - **When** the document inbox or recovery storage receives it
  - **Then** it is rejected before queue normalisation (`testRemoteAuthorityIsRejectedBeforeQueueNormalizationCanDiscardIt` in `app/Tests/DocumentInboxTests.swift`).

### US3: Layout and session restore are bounded and honest (Priority: P2)

As a returning user, I get my panes and open notes back, minus anything gone, and a damaged layout file cannot crash or inflate the app.

**Acceptance Scenarios**:
- **Scenario 1: Restore skips what no longer exists**
  - **Given** a saved session naming a deleted note and a pane whose notes are all gone
  - **When** it is restored
  - **Then** the missing notes are skipped, the empty pane restores as pristine, and untitled documents are not carried across launches (`testARestoreSkipsDocumentsThatNoLongerExist`, `testAPaneWhoseNotesAreAllGoneRestoresAsPristine`, `testUntitledDocumentsAreNotCarriedAcrossLaunches` in `app/Tests/SessionStateTests.swift`).
- **Scenario 2: Persisted structure is capped**
  - **Given** a layout or session beyond the caps
  - **When** it is decoded
  - **Then** it is rejected or recovered according to the entry point, with at most 16 panes, depth 15 and 12 children per split (`SplitLayout.maximumPanes`, `maximumDepth`, `maximumChildrenPerSplit` in `app/MarkDevKit/Splits/SplitLayout.swift`) and at most 256 documents and 1 MiB encoded for sessions (`app/MarkDevKit/Workspace/SessionState.swift`; `app/Tests/SessionSplitHardeningTests.swift`).
- **Scenario 3: Exactly one restore claim wins**
  - **Given** concurrent restore attempts
  - **When** they race
  - **Then** one wins (`testConcurrentRestoreClaimsHaveExactlyOneWinner`).

### US4: Quick Look previews with a reduced, sandboxed surface (Priority: P2)

As a Finder user, I get a read-only preview built from the same parser and renderer as the editor, in a sandboxed extension that does not link the editor, terminal or diagnostics.

**Acceptance Scenarios**:
- **Scenario 1: The extension compiles a curated subset**
  - **Given** `project.yml`
  - **When** the `MarkDevQuickLook` target is generated
  - **Then** it lists only the canonical `Core/`, `Editor/` and `Render/` sources, compiles under `MARKDEV_QUICKLOOK`, links `SwiftMath` and `BeautifulMermaid` but not `SwiftTerm` or `MarkDevKit`, and is sandboxed with read-only user-selected file access (`project.yml`, `app/MarkDevQuickLook/MarkDevQuickLook.entitlements`).
- **Scenario 2: Registration is not mistaken for delivery**
  - **Given** a locally built, ad-hoc or development-signed app
  - **When** `just preview-status` reports a registration
  - **Then** the documentation states that this does not establish Gatekeeper acceptance or Finder preview delivery on another Mac (`README.md`, `docs/troubleshooting.md`, `tools/release/quicklook_registration.py`).

### US5: The optional agent harness is bounded and reports refusals (Priority: P3)

As a user who chooses the MANVI engine in the Assist panel, a run cannot hang or flood the window, and a refused write is shown as refused.

**Acceptance Scenarios**:
- **Scenario 1: Hostile wire values are clamped and refusals are recognised**
  - **Given** NDJSON events with hostile usage numbers, and a policy denial
  - **When** `HarnessEvent` decodes them
  - **Then** the numbers are clamped at the wire boundary and the denial is a refusal row, not a completed tool (`testHostileUsageNumbersAreClampedAtTheWireBoundary`, `testAPolicyDenialIsRecognisedAsARefusal` in `app/Tests/HarnessTests.swift`).
- **Scenario 2: Output is capped and the cap is reported**
  - **Given** a run producing unbounded stdout, stderr or events
  - **When** it exceeds `HarnessRun` limits (4 MiB transcript, 512 KiB buffered stdout, 20,000 events in `app/MarkDevKit/Harness/HarnessRun.swift`)
  - **Then** the transcript is truncated and the truncation is reported rather than shown as complete.

### US6: Diagnostics are local, bounded and private (Priority: P3)

As a user filing a bug, I can export a support report that contains no seeded secrets, home paths or URL credentials, written atomically and privately.

**Acceptance Scenarios**:
- **Scenario 1: A report leaks nothing seeded**
  - **Given** diagnostics seeded with secrets, paths and URL credentials
  - **When** a report is exported
  - **Then** it is deterministic and contains none of them, and metadata never reads environment values (`testSupportReportIsDeterministicAndContainsNoSeededSecretsPathsOrURLCredentials`, `testCurrentMetadataNeverReadsEnvironmentValues` in `app/Tests/DiagnosticsPrivacyTests.swift`).
- **Scenario 2: Export is atomic and refuses redirected destinations**
  - **Given** a symlinked destination directory, or one that changes before commit
  - **When** an export runs
  - **Then** it refuses without touching the target (`testExportRefusesASymlinkedDestinationDirectoryWithoutTouchingItsTarget`, `testExportFailsClosedWhenTheDestinationDirectoryChangesBeforeCommit`).

## 3. Success Metrics & Testability Criteria

- **SC-001**: `just check` runs the site check, release-tool unit tests, `cargo fmt --check`, clippy with warnings denied, and both test suites (`justfile`).
- **SC-002**: The Swift test target contains 1,991 `func test` declarations across 108 files under `app/Tests` (counted with `rg` during authoring; this counts declarations, not a passing run).
- **SC-003**: Persisted layout and session limits are the constants above, each with a hardening test (`app/Tests/SessionSplitHardeningTests.swift`, `app/Tests/SplitLayoutTests.swift`).
- **SC-004**: The editor keystroke and caret gates stay within `docs/performance.md`: under 50 ms (debug) and under 16.6 ms respectively, asserted in `app/Tests/EditorPerformanceTests.swift`.
- **SC-005**: `just check-specs` runs `devcouncil spec validate --all --strict` from the repository root and exits 0.

## 4. Edge Cases & Exclusions

- **Exclusion**: Quick Look delivery. The repository's own notes (`CLAUDE.md`, `README.md`) say registration with `pluginkit` is not proof the extension is launched and that an ad-hoc or Apple Development signature was observed not to be loaded by `pkd`; nothing here claims Finder preview works for other users.
- **Exclusion**: Release-mode Swift editor performance is unverified (`docs/performance.md`).
- **Exclusion**: The recovery journal is not an autosave of unsaved text, and its SHA-256 field is a corruption check, not authentication against a hostile same-user process (`docs/architecture.md` section 5).
- **Exclusion**: Distribution. Published `v0.0.3` is Apple silicon only, ad-hoc signed and not notarized (`README.md`); notarisation is a separate gate.
- **Edge**: The throwaway workspace SwiftUI builds for each file open must not receive the document queue; surfaces register with a token and report readiness (`app/MarkDevKit/Workspace/DocumentInbox.swift`, `app/MarkDevKit/Workspace/DocumentSurface.swift`).
