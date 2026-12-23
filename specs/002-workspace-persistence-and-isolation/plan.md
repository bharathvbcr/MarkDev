# Implementation Plan: 002 - Workspace, Persistence and Isolation

## 1. Technical Context

- **Languages**: Swift (SwiftUI, AppKit, TextKit 2, CryptoKit, Darwin) over the Rust C ABI of specification 001. Xcode 27 and macOS 26 deployment target, pinned by `just verify-toolchain` and `project.yml`.
- **Targets** (`project.yml`, which generates the gitignored `MarkDev.xcodeproj` and the plists): `MarkDevKit` (shared framework: `app/MarkDevKit/{Brand,Core,Design,Diagnostics,Editor,Harness,Intelligence,Navigator,Render,Splits,Terminal,Vault,Workspace}`), `MarkDev` (app: `app/MarkDev/`), `MarkDevQuickLook` (`.appex`: `app/MarkDevQuickLook/`) and `MarkDevKitTests` (`app/Tests/`).
- **Dependencies** (Swift packages, locked by `Package.resolved` and consumed with `-onlyUsePackageVersionsFromResolvedFile`): `SwiftMath`, `BeautifulMermaid`, `SwiftTerm`.
- **Persistence**: documents and vault files on disk; `RecoveryJournal` (bounded two-copy journal, up to 256 entries), `SessionState` (bounded JSON), `SavedVaultStore`, diagnostics in a bounded ring with OS and rotating-JSONL sinks. No database.
- **Concurrency model**: `LocalDocumentIO` is an actor that admits a finite number of reads, authorisations, creates and save transactions; `WorkspaceIOLifecycle` tokens reject superseded completions (`app/MarkDevKit/Workspace/`).
- **Gates**: `just check` and `just ci-local` in `justfile`; `.github/workflows/ci.yml` runs `just ci-core` on `macos-26` (on `macos-26-intel`, `just ci-core-intel`, which runs `just test-release-native` instead of all of `just test-release`) and the Swift suite on an `xcode-27` runner. Release contracts: `tools/release/project_contract.py` and the `tools/release/test_*.py` unit tests (`just test-release`).

## 2. Constitution Check & Complexity Tracking

Judged against DevCouncil's `constitution.md`, which is DevCouncil-specific. MarkDev has no repo-local principles document equivalent to it, so none was created.

| Article | Status | Compliance Details / Justification |
| :--- | :--- | :--- |
| **I: Library-First** | PASSED | `MarkDevKit` is a framework linked by the app; the Quick Look extension compiles a curated source subset instead of linking it. |
| **II: CLI as First-Class Consumer** | N/A | MarkDev is a GUI app. Its scriptable surfaces are `just` recipes and `tools/release/*.py`. |
| **III: Test-First** | PASSED | Hardening areas have dedicated test files (for example `app/Tests/RecoveryJournalTests.swift`, `WorkspaceSaveConcurrencyTests.swift`). Test-before-code ordering was not re-verified. |
| **IV: Fail-Closed Gates** | PASSED | Over-limit, symlinked, remote-authority and ambiguous-recovery inputs are refused; `docs/performance.md` states what is unverified rather than implying a gate. |
| **V: Single Source of Truth** | PASSED | `project.yml` generates the project and plists; the logo has one definition in `app/MarkDevKit/Brand/MarkDevLogo.swift`; `HiddenRanges` owns what is collapsed. |
| **VI: Memory & Allocator Symmetry** | N/A | Swift owns its memory; the FFI free rules are covered in specification 001. |
| **VII: Simplicity Limit (<= 3 modules)** | N/A | A DevCouncil module-count convention; the three Xcode targets here are an app, a framework and an extension. |
| **VIII: Anti-Abstraction** | PASSED | The Quick Look preview is the editor in reading mode, not a second renderer (`CLAUDE.md`, "Preview"). |
| **IX: Observability & Auditability** | PASSED | `app/MarkDevKit/Diagnostics/` provides a bounded local event ring with privacy tests; nothing is sent off the machine by it. |

## 3. Complexity Tracking

*None for shipped work.* The open tasks in `tasks.md` are verification and distribution evidence (Release-mode editor timing, Developer ID and notarisation), not new modules.
