# Data Model

## 1. Entities & Types

No database. The entities are the Rust records that cross the C ABI and the vault's in-memory structures.

| Entity | Defined in | Notes |
| :--- | :--- | :--- |
| `ParseResult` | `core/crates/markdev-md/src/model.rs` | Flat `spans`, `markers`, `blocks` plus interned strings. `blocks` is a pre-order walk and is never sorted; `spans` and `markers` are sorted by `(start, end)`. |
| `SpanKind`, `BlockKind`, `CalloutKind` | `core/crates/markdev-md/src/model.rs` | Discriminants are shared with `app/MarkDevKit/Core/MarkdownModel.swift`; append, never renumber. |
| `Utf16Mapper` | `core/crates/markdev-md/src/model.rs` | Converts Rust byte offsets to UTF-16 code units; `MDUTF16_CHECKPOINT_BYTES` is 64. |
| `Document`, `Reparse` | `core/crates/markdev-md/src/incremental.rs` | Owns text and the current parse; `replace` returns `Reparse::Shifted` or a reparse scope. |
| `ParseError` | `core/crates/markdev-md/src/parse.rs` | `SourceTooLarge`, `TooManyEvents`, `TooDeep`, `TooManyRecords`, `TooManyStrings`, `StringTooLong`, `TooManyStringBytes`, `InteriorNul`. |
| `Vault`, `Note`, `Graph` | `core/crates/markdev-vault/src/{index,note,graph}.rs` | In-memory note metadata, links, backlinks; `Graph` carries `truncated` and `total_notes`. |
| `HighlightSpan` | `core/crates/markdev-highlight/src/lib.rs` | UTF-16 spans per fenced block. |
| Opaque handles | `core/src/ffi.rs` | `ParseHandle`, `HTMLHandle`, `DocumentHandle`, `VaultHandle`, `HighlightHandle`, each with a `*_free` export. |
| `VaultSnapshot`, `VaultManifest`, `DeviceKeyPair` | `core/crates/markdev-sync/src/{snapshot,envelope}.rs` | Opt-in sync records; sealed with an envelope capped by `MAX_ENVELOPE_BYTES`. |

## 2. Limits (`core/crates/markdev-md/src/model.rs`, `core/include/markdev.h`)

`MAX_DOCUMENT_BYTES` 16 MiB, `MAX_PARSE_EVENTS` 2,000,000, `MAX_PARSE_NESTING` 256, `MAX_STRUCTURAL_RECORDS` 1,000,000, `MAX_INTERNED_STRINGS` 65,536, `MAX_INTERNED_STRING_BYTES` 4 KiB, `MAX_TOTAL_STRING_BYTES` 4 MiB. The header mirrors them as `MDMAX_*` and adds the highlight, HTML export, site and vault limits.

## 3. Invariants

- Every offset that crosses the FFI is a UTF-16 code unit.
- Syntax markers are derived structurally: any part of a construct's range its children do not cover.
- A parse error or limit refusal never mutates an existing `Document`.
- Vault containment compares path components, never string prefixes.
- `md_abi_version` changes whenever a crossing struct layout changes.
