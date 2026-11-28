# Feature: 001 - Rust Core Engine

**Status**: Active Specification | **Canonical Owner**: MarkDev (`core/`) | **Implementation State**: Shipped; three documentation and wiring gaps open (see `tasks.md` Phase 7).

## 1. Problem Statement & Motivation

MarkDev's editor redraws Markdown in place on every keystroke, so the parser, vault index and exporters cannot live in the UI process as ad-hoc Swift. They are a Rust workspace under `core/` that knows nothing about AppKit: it turns Markdown into flat, ordered, UTF-16-addressed records that Swift copies into its own model, answers vault questions (backlinks, search, graph, rename) and renders HTML. The failure modes this layer exists to prevent are:

- A byte offset reaching `NSTextStorage` (which indexes by UTF-16), which only shows up once a note contains non-ASCII text.
- An untrusted or enormous note exhausting memory or stack in the parser, highlighter, exporter or vault scan.
- A stale `libmarkdev.a` silently misreading struct layouts, or a header constant that Swift's ClangImporter drops without an error.
- A vault rename or scan escaping the vault root, or rewriting text the reader marked as code.

The core is split into crates so an embedder takes only what it uses (`core/Cargo.toml`): `markdev-md` (parser, incremental engine, Obsidian dialect), `markdev-highlight` (tree-sitter), `markdev-html` (HTML and static-site export), `markdev-vault` (index, search, graph, rename) and `markdev-sync` (opt-in encrypted vault sync). The umbrella package `markdev` re-exports the first four under their old paths and owns the C ABI (`core/src/ffi.rs`, header `core/include/markdev.h`).

This specification describes the core as it ships. The Swift application that consumes it is specified in `specs/002-workspace-persistence-and-isolation`.

## 2. User Stories & Acceptance Scenarios

### US1: A bounded parse into a flat UTF-16 model (Priority: P1)

As the editor, I get spans, markers and blocks addressed in UTF-16 code units, or a typed refusal, so a hostile or oversized note cannot exhaust the process and a non-ASCII note cannot misplace styling.

**Acceptance Scenarios**:
- **Scenario 1: Limits accept the boundary and reject the next unit**
  - **Given** a document of exactly `MAX_DOCUMENT_BYTES` bytes, and one byte more
  - **When** each is passed to `parse_checked`
  - **Then** the first parses and the second returns `ParseError::SourceTooLarge`, as pinned by `one_shot_parse_accepts_exactly_the_limit_and_rejects_plus_one` in `core/tests/parser_limits.rs`.
- **Scenario 2: Nesting, record and string caps fail with a named error**
  - **Given** input at and just past `MAX_PARSE_NESTING`, `MAX_STRUCTURAL_RECORDS` and the interned-string caps
  - **When** it is parsed
  - **Then** the boundary parses and the next frame, record or string returns `TooDeep`, `TooManyRecords` or `StringTooLong` (`parser_accepts_the_nesting_boundary_and_rejects_the_next_frame`, `parser_rejects_the_first_structural_record_past_the_cap`, `individual_interned_strings_are_bounded_before_copying`).
- **Scenario 3: Obsidian syntax is parsed without plugins**
  - **Given** callouts of every type and alias, fold signs, `==highlights==`, `%%comments%%`, embeds and block references
  - **When** the note is parsed
  - **Then** each becomes the documented block or span kind (`every_obsidian_callout_type_and_alias_is_a_callout`, `callout_fold_signs_and_titles_are_carried` in `core/tests/obsidian_dialect.rs`; `core/tests/dialect_inventory.rs`).

### US2: Typing in prose does not reparse (Priority: P1)

As the editor, I keep the previous parse and shift offsets when an edit provably cannot change structure, and I get a full reparse for every other edit, so keystrokes stay cheap without ever showing a wrong structure.

**Acceptance Scenarios**:
- **Scenario 1: Inert prose typing is shift-only**
  - **Given** a plain-prose paragraph clear of block markers and line-start indentation
  - **When** an inert word without newlines is typed inside it
  - **Then** `Document::replace` reports `Reparse::Shifted` and the result equals a from-scratch parse (`typing_in_plain_prose_needs_no_reparse` in `core/tests/incremental.rs`).
- **Scenario 2: Ambiguous edits fall back and stay correct**
  - **Given** an edit that touches inline constructs, trailing spaces at block end, or spans two blocks
  - **When** it is applied
  - **Then** the engine reparses fully and still equals a fresh parse (`typing_in_a_block_with_inline_constructs_falls_back`, `inserting_trailing_space_at_block_end_reparses`, `replacing_across_two_blocks_stays_correct`; the property tests in the same file).

### US3: The C ABI refuses drift and bad input (Priority: P1)

As the Swift host, I get a loud failure at launch when `libmarkdev.a` and the app disagree, and null or refused results, never undefined behaviour, for invalid pointers, lengths or UTF-8.

**Acceptance Scenarios**:
- **Scenario 1: ABI version is asserted at startup**
  - **Given** Swift expecting ABI version 3 (`MarkDevCore.expectedABIVersion` in `app/MarkDevKit/Core/ParsedDocument.swift`)
  - **When** `md_abi_version()` returns a different number
  - **Then** the app refuses with an ABI-mismatch message instead of misreading struct layouts.
- **Scenario 2: Every header constant is importable by Swift**
  - **Given** the generated `core/include/markdev.h`
  - **When** `core/tests/header_contract.rs` checks each `#define`
  - **Then** a constant outside the grammar Swift's ClangImporter accepts fails the test and is named (`every_generated_constant_is_visible_to_swift`).
- **Scenario 3: Invalid pointer and length pairs are rejected atomically**
  - **Given** a null pointer with non-zero length, invalid UTF-8, or a replacement that would exceed the limit
  - **When** the call is made through `md_parse`, `md_document_new` or `md_document_replace`
  - **Then** it is refused and an existing document is not mutated (`incremental_replacement_pointer_pairs_and_utf8_are_rejected_atomically` in `core/tests/parser_limits.rs`).

### US4: Vault index, search, graph and rename stay inside the vault (Priority: P2)

As a reader of a folder vault, I get backlinks, whole-word unlinked mentions, ranked search, a deterministic link graph and link-preserving rename, and none of it follows a symlink out of the vault or rewrites code.

**Acceptance Scenarios**:
- **Scenario 1: A scan never indexes outside the root or runs unbounded**
  - **Given** symlinks to a tree outside the vault, self or parent symlinks, deep trees and huge fan-out
  - **When** `md_vault_open` scans the vault
  - **Then** nothing outside the root is indexed, and caps on depth, entries and bytes end the scan with an explicit incomplete-coverage report (`scan_never_indexes_a_markdown_tree_outside_the_vault_through_a_symlink`, `scan_depth_limit_is_bounded_and_explicitly_incomplete`, `scan_huge_fanout_stops_at_the_entry_limit_and_reports_the_cap` in `core/tests/vault_containment.rs`).
- **Scenario 2: Rename rewrites links and only links**
  - **Given** a note linked by wikilinks and Markdown links, with the same text inside a code fence
  - **When** the note is renamed
  - **Then** the live links are rewritten, protected ranges are untouched, a rename onto an existing path or case variant is refused (`renaming_rewrites_wikilinks_that_resolved_to_the_note`, `renaming_to_an_existing_path_is_refused`, `renaming_onto_a_case_variant_of_an_existing_file_is_refused` in `core/tests/vault_rename.rs`; `core/tests/rename_stress.rs`).
- **Scenario 3: The graph is deterministic and capped honestly**
  - **Given** a vault larger than `MAX_NODES`
  - **When** the graph is built
  - **Then** `truncated` is set and `total_notes` is carried beside the node count, while a graph that fits or is merely filtered is not marked truncated (`core/tests/graph.rs`, the tests around line 442 and `a_graph_that_fits_is_not_marked_truncated`).

### US5: HTML, site export and highlighting are bounded and inert (Priority: P2)

As an exporter, I get a self-contained HTML document or a static site whose output cannot overwrite the vault or fetch from outside it, and highlighting that refuses oversized input.

**Acceptance Scenarios**:
- **Scenario 1: Export confines reads and writes**
  - **Given** a vault with a link or embed pointing outside the root
  - **When** `export_site` runs into an output directory
  - **Then** outside files are not embedded, the site cannot overwrite the vault, and a second export replaces pages in place (`site_export_confines_reads_to_vault_root_and_does_not_embed_outside_files`, `the_site_cannot_overwrite_the_vault`, `a_second_export_replaces_pages_in_place` in `core/tests/site_export.rs`).
- **Scenario 2: Highlight limits accept the boundary and reject the next unit**
  - **Given** code of exactly `MDMAX_HIGHLIGHT_CODE_BYTES` and one byte more
  - **When** `md_highlight` is called
  - **Then** the first is highlighted and the second refused (`highlight_accepts_exactly_the_code_limit_and_rejects_plus_one` in `core/tests/highlight_limits.rs`).

### US6: Optional end-to-end-encrypted vault sync (Priority: P3)

As a user who opts in, my vault can be sealed, signed and exchanged through a relay without the core depending on it; as everyone else, I never load it.

**Acceptance Scenarios**:
- **Scenario 1: Unsafe configuration and tampering fail closed**
  - **Given** a non-HTTPS relay URL, a wrong key, a revoked certificate or tampered ciphertext
  - **When** the adapter validates the session or opens an envelope
  - **Then** it refuses (`offline_first_entitlement_and_https_url_gates_refuse_unsafe_configs`, `wrong_key_revoked_cert_and_tampered_ciphertext_fail_closed` in `core/crates/markdev-sync/src/lib.rs`).
- **Scenario 2: Unsafe vault paths never sync**
  - **Given** git aliases, Windows-reserved names, symlinked intermediate directories or case-fold collisions
  - **When** a snapshot is built or applied
  - **Then** they are rejected and conflicts produce conflict copies rather than overwrites (`s1_and_s5_reject_git_aliases_windows_reserved_symlinks_and_casefold_nfc_collisions`, `s3_and_three_way_merge_never_overwrite_existing_conflict_copies`).

## 3. Success Metrics & Testability Criteria

- **SC-001**: A release parse of a synthetic 10,000-line document finishes under one 60 fps frame (16.6 ms), asserted by `full_parse_of_ten_thousand_lines_fits_in_a_frame` in `core/tests/performance.rs` and run by `just ci-core`.
- **SC-002**: The header declares exactly the 45 `md_*` functions that `core/src/ffi.rs` exports with `#[no_mangle]` (counted with `rg` during authoring: 45 and 45), and `md_abi_version` equals the Swift `expectedABIVersion` of 3.
- **SC-003**: Every `pub const` in the generated header passes `core/tests/header_contract.rs`.
- **SC-004**: Each documented limit (document bytes, parse nesting, structural records, interned strings, highlight code bytes, vault scan caps) has a test that accepts the boundary and rejects the next unit.
- **SC-005**: Incremental parsing is gated on behaviour (`Reparse::Shifted`), not on time; `docs/performance.md` states that no duration is asserted for it.
- **SC-006**: `just check-specs` runs `devcouncil spec validate --all --strict` from the repository root and exits 0.

## 4. Edge Cases & Exclusions

- **Exclusion**: No release-mode timing of the Swift editor path is claimed; `docs/performance.md` says it is unverified.
- **Exclusion**: `markdev-sync` is not re-exported by the umbrella crate, not in the C ABI and not referenced by the Swift app (`rg` over the repository outside `core/crates/markdev-sync` found only `core/Cargo.toml` and `core/Cargo.lock`). Its relay protocol is owned by a different repository and is not verified here.
- **Exclusion**: Zero-copy across the FFI is not claimed; Swift copies returned records.
- **Edge**: Block descriptors are a pre-order walk and are never sorted; spans and markers are sorted by `(start, end)`.
- **Edge**: An unbuilt `core/target/` means no Rust test result is claimed by this specification.
