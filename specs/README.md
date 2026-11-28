# MarkDev Specifications

7-layer specifications in the DevCouncil format (`devcouncil spec`), describing MarkDev as it ships plus the open work the repository itself records (`docs/architecture.md`, `docs/performance.md`, `CLAUDE.md`). MarkDev has no repo-local constitution; each `plan.md` judges the spec against the applicable articles of DevCouncil's `constitution.md` and marks the rest N/A.

## Active Specifications

| ID | Title | Scope | State | Entry |
| :--- | :--- | :--- | :--- | :--- |
| `001` | Rust Core Engine | Parser and limits, incremental engine, C ABI and header contract, vault index, search, graph and rename, HTML and site export, highlighting, opt-in sync crate | Shipped; two documentation gaps open | [`001-rust-core-engine/spec.md`](001-rust-core-engine/spec.md) |
| `002` | Workspace, Persistence and Isolation | Save transactions and recovery journal, bounded file readers, session and split layout, Quick Look extension isolation, MANVI harness, diagnostics | Shipped as 0.0.5; Release-mode timing and Quick Look delivery evidence open | [`002-workspace-persistence-and-isolation/spec.md`](002-workspace-persistence-and-isolation/spec.md) |

## Validation

The gate is `just check-specs`, which runs `devcouncil spec validate --all --strict` (from the repository root) and is part of `just check` and `just ci-local`. It needs the `devcouncil` binary on `PATH` and fails loudly without it; it is not run in GitHub Actions. If your `devcouncil` predates `--all`, validate each spec instead:

```bash
devcouncil spec validate 001-rust-core-engine --strict
devcouncil spec validate 002-workspace-persistence-and-isolation --strict
```
