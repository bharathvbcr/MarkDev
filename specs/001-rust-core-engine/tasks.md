# Tasks: 001 - Rust Core Engine

## Phase 1: Parser and Limits (Shipped)
- [x] [T-001] [US1] Parse CommonMark plus Obsidian dialect into a flat UTF-16 model `core/crates/markdev-md/src/parse.rs` `core/crates/markdev-md/src/model.rs` `core/crates/markdev-md/src/obsidian.rs` tests: cargo test --locked --manifest-path core/Cargo.toml --test obsidian_dialect
- [x] [T-002] [P] [US1] Bound document size, events, nesting, records and interned strings with typed errors `core/crates/markdev-md/src/parse.rs` `core/tests/parser_limits.rs` tests: cargo test --locked --manifest-path core/Cargo.toml --test parser_limits
- [x] [T-003] [P] [US1] Validate math and highlight delimiters so a dollar sign or equals sign only vanishes as a real delimiter `core/tests/math.rs` `core/tests/prose.rs`

## Phase 2: Incremental Engine (Shipped)
- [x] [T-004] [US2] Keep a shift-only fast path for inert prose and reparse everything else `core/crates/markdev-md/src/incremental.rs` `core/tests/incremental.rs` tests: cargo test --locked --manifest-path core/Cargo.toml --test incremental
- [x] [T-005] [P] [US2] Characterise the structural syntax-marker rule as what a live-preview reader sees `core/tests/live_preview.rs`

## Phase 3: C ABI (Shipped)
- [x] [T-006] [US3] Export the 45 `md_*` functions and the ABI version `core/src/ffi.rs` `core/include/markdev.h` `core/include/module.modulemap`
- [x] [T-007] [P] [US3] Assert the ABI version from Swift at startup `app/MarkDevKit/Core/ParsedDocument.swift` `app/Tests/ParsedDocumentTests.swift`
- [x] [T-008] [P] [US3] Hold every generated header constant to the grammar Swift imports `core/tests/header_contract.rs` `core/build.rs` `core/cbindgen.toml` tests: cargo test --locked --manifest-path core/Cargo.toml --test header_contract

## Phase 4: Vault (Shipped)
- [x] [T-009] [US4] Index notes, resolve links, compute backlinks and unlinked mentions `core/crates/markdev-vault/src/index.rs` `core/crates/markdev-vault/src/note.rs` `core/tests/vault.rs`
- [x] [T-010] [P] [US4] Contain scans to the vault root and report incomplete coverage `core/tests/vault_containment.rs` tests: cargo test --locked --manifest-path core/Cargo.toml --test vault_containment
- [x] [T-011] [P] [US4] Rename notes atomically, rewriting links but not protected code ranges `core/crates/markdev-vault/src/rename.rs` `core/tests/vault_rename.rs` `core/tests/rename_stress.rs`
- [x] [T-012] [P] [US4] Search and lay out the link graph deterministically with an honest cap `core/crates/markdev-vault/src/search.rs` `core/crates/markdev-vault/src/graph.rs` `core/tests/graph.rs`

## Phase 5: Export and Highlight (Shipped)
- [x] [T-013] [US5] Render inert standalone HTML with sanitised destinations `core/crates/markdev-html/src/lib.rs` `core/tests/html_export.rs` `core/tests/html_fragment.rs`
- [x] [T-014] [P] [US5] Export a static site confined to the vault root `core/crates/markdev-html/src/site.rs` `core/tests/site_export.rs`
- [x] [T-015] [P] [US5] Highlight fenced code with bounded tree-sitter grammars `core/crates/markdev-highlight/src/lib.rs` `core/tests/highlight.rs` `core/tests/highlight_limits.rs`

## Phase 6: Gates and Optional Sync (Shipped)
- [x] [T-016] [US1] Gate parse speed in release and scaling in every profile `core/tests/performance.rs` `docs/performance.md` tests: cargo test --locked --release --manifest-path core/Cargo.toml --test performance
- [x] [T-017] [P] [US1] Derive the documented performance table from the test assertions `core/tests/docs_contract.rs` `docs/performance.md` tests: cargo test --locked --manifest-path core/Cargo.toml --test docs_contract
- [x] [T-018] [P] [US6] Seal, sign and apply vault snapshots through an opt-in adapter `core/crates/markdev-sync/src/envelope.rs` `core/crates/markdev-sync/src/snapshot.rs` `core/crates/markdev-sync/src/session.rs` `core/crates/markdev-sync/src/auth.rs` `core/crates/markdev-sync/src/cert.rs` `core/crates/markdev-sync/src/fs_safe.rs`
- [x] [T-019] [P] [US1] Run the core gate in CI on both architectures `justfile` `.github/workflows/ci.yml`

## Phase 7: Open Work Found During Authoring
- [x] [T-020] [US1] Run the specification gate locally through `just check-specs` `justfile` `specs/README.md`
- [ ] [T-021] [P] [US1] Correct the stale component paths in the architecture document (it names a parser, HTML, highlight and vault module under the old `core/src` layout, which now holds only the FFI and umbrella files; the code lives under `core/crates/`) `docs/architecture.md` `core/src/lib.rs`
- [ ] [T-022] [P] [US6] Document `markdev-sync` where the other crates are listed, and state that the umbrella crate and the app do not use it `docs/core-integration.md` `core/src/lib.rs` `core/crates/markdev-sync/src/lib.rs`
