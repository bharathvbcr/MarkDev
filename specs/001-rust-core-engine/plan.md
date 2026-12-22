# Implementation Plan: 001 - Rust Core Engine

## 1. Technical Context

- **Language**: Rust, edition 2021, `rust-version = "1.100"`, toolchain pinned by `rust-toolchain.toml` and `just verify-core-toolchain` (`core/Cargo.toml`).
- **Workspace**: root package `markdev` (staticlib plus lib, `libmarkdev.a`) with member crates `core/crates/markdev-md`, `markdev-highlight`, `markdev-html`, `markdev-vault` and `markdev-sync`. `default-members` lists every member so a bare `cargo test` still covers them.
- **Features** of the umbrella package: `ffi` (C ABI and cbindgen header), `highlight` (tree-sitter), `mathml` (MathML in HTML export), all default.
- **Boundary**: `core/src/ffi.rs` (45 `#[no_mangle]` exports), generated header `core/include/markdev.h` plus `core/include/module.modulemap`, ABI version in `md_abi_version`. The editor path crosses as flat structs; vault queries cross as JSON.
- **Persistence**: none in the core except what the vault scan reads and what rename and site export write; Swift owns every other file.
- **Gates**: `just test-core`, `just test-core-features` (three non-default feature sets), `just lint-core` (clippy `-D warnings`), `just fmt-check`, `just ci-core` (adds toolchain verification and the release `performance` test); `.github/workflows/ci.yml` runs `just ci-core` on `macos-26`, and on `macos-26-intel` `just ci-core-intel`, the same checks with only the CPU-dependent release tests (`just test-release-native`).
- **Docs contract**: `core/tests/docs_contract.rs` derives the performance table in `docs/performance.md` from the assertions in code.

## 2. Constitution Check & Complexity Tracking

Judged against DevCouncil's `constitution.md`, which is DevCouncil-specific. MarkDev has no repo-local principles document equivalent to it (`AGENTS.md` and `CLAUDE.md` are navigation and engineering notes), so no repo-local constitution was created.

| Article | Status | Compliance Details / Justification |
| :--- | :--- | :--- |
| **I: Library-First** | PASSED | The core is a set of library crates; embedders take modules by feature or by crate (`core/Cargo.toml`, `docs/core-integration.md`). |
| **II: CLI as First-Class Consumer** | N/A | The core ships no CLI. Its scriptable surface is the `just` recipes. |
| **III: Test-First** | PASSED | Limits, drift and containment each have a boundary test (`core/tests/parser_limits.rs`, `header_contract.rs`, `vault_containment.rs`). Test-before-code ordering was not re-verified. |
| **IV: Fail-Closed Gates** | PASSED | Over-limit input returns a typed error or null; `docs_contract.rs` fails when documentation names a gate the code does not apply. |
| **V: Single Source of Truth** | PASSED | The header is generated from `ffi.rs` by cbindgen; the performance table is derived from the test assertions. Known drift: `docs/architecture.md` still names pre-split paths (Phase 7). |
| **VI: Memory & Allocator Symmetry** | PASSED | Each handle type has a matching `md_*_free` export (`md_free`, `md_html_free`, `md_document_free`, `md_vault_free`, `md_highlight_free`). Cross-allocator behaviour was not independently audited. |
| **VII: Simplicity Limit (<= 3 modules)** | N/A | The five-crate split is deliberate and documented in `core/Cargo.toml`; the article's module count is a DevCouncil convention. |
| **VIII: Anti-Abstraction** | PASSED | The umbrella crate re-exports instead of wrapping; `markdev-sync` is kept out of the umbrella. |
| **IX: Observability & Auditability** | N/A | The core emits no events; the Swift diagnostics layer is covered by specification 002. |

## 3. Complexity Tracking

*None for shipped work.* The open tasks are documentation drift and a missing wiring entry; they add no module.
