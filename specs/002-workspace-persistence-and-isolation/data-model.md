# Data Model

## 1. Entities & Types

No database. The entities are Swift types and the files they persist.

| Entity | Defined in | Notes |
| :--- | :--- | :--- |
| `Workspace` | `app/MarkDevKit/Workspace/Workspace.swift` | Observable window state: layout, panes, open documents; prunes orphaned panes whenever the layout changes. |
| `LocalDocumentIO` | `app/MarkDevKit/Workspace/LocalDocumentIO.swift` | Actor admitting a finite number of reads, authorisations, creates and save transactions. |
| `WorkspaceIOLifecycle` | `app/MarkDevKit/Workspace/WorkspaceIOLifecycle.swift` | Tokens that reject completions superseded by a newer operation. |
| `SecureLocalFileSystem` | `app/MarkDevKit/Workspace/SecureLocalFileSystem.swift` | Descriptor-relative opens, stage and publish; refuses symlinks and special files. |
| `RecoveryJournal` | `app/MarkDevKit/Workspace/RecoveryJournal.swift` | Two-copy bounded journal of save-transaction phases (`preparing`, `staged`, `publishing`, `committed`, `indeterminate`); at most 256 entries. |
| `SessionState` | `app/MarkDevKit/Workspace/SessionState.swift` | Bounded JSON of panes and documents: 32 per pane, 256 total, 16,384 URL bytes, 1 MiB encoded, nesting 128. |
| `SplitLayout` | `app/MarkDevKit/Splits/SplitLayout.swift` | Pure value-type pane tree: 16 panes, depth 15, 12 children per split. |
| `DocumentInbox` | `app/MarkDevKit/Workspace/DocumentInbox.swift` | Buffers Launch Services file opens until a ready surface registers. |
| `SavedVaultStore` | `app/MarkDevKit/Vault/SavedVaultStore.swift` | Saved Vaults list. |
| `HarnessRun`, `HarnessEvent`, `HarnessSettings` | `app/MarkDevKit/Harness/` | Subprocess lifecycle, decoded NDJSON events, executable and provider settings. |
| `DiagnosticsCenter` | `app/MarkDevKit/Diagnostics/DiagnosticsCenter.swift` | Bounded local event ring with OS and rotating-file sinks and a support-report exporter. |
| `MarkDevCore` | `app/MarkDevKit/Core/ParsedDocument.swift` | Swift side of the C ABI; carries `expectedABIVersion` (3). |

## 2. Invariants

- Text storage always holds the real Markdown; collapsed markers shrink to `EditorTheme.hiddenMarkerFontSize` but are never removed, so copy, undo and find operate on the document the user has.
- `HiddenRanges` is the single source of truth for what is collapsed, shared by the editor and the read-only renderer.
- A document is never marked clean while an edit newer than the saved snapshot exists (edit generation, `WorkspaceSaveConcurrencyTests`).
- A recovery record is an observation that must be revalidated, never a live capability.
- Whole-document assistance reports its caps (`DocumentAssistant.maximumPasses`, `AssistScope.maximumLength`) rather than presenting a partial reading as complete.
- Generated files (`MarkDev.xcodeproj`, plists, `app/MarkDev/Assets.xcassets`) are never hand-edited; `project.yml` is the source.
