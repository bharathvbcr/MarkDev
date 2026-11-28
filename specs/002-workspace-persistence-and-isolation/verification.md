# Verification Plan: 002 - Workspace, Persistence and Isolation

## Deterministic Verification Matrix

| Check | Command | Expected Outcome | Run during authoring |
| :--- | :--- | :--- | :--- |
| Spec schema and strictness | `devcouncil spec validate 002-workspace-persistence-and-isolation --strict --json --project-root /Users/bharath/Code/devtools/MarkDev` | `valid: true`, no blocking findings | yes |
| Swift test declarations | `rg -c 'func test' /Users/bharath/Code/devtools/MarkDev/app/Tests` summed | 1,991 across 108 files | yes (a count, not a run) |
| Quick Look source subset | read `MarkDevQuickLook` in `/Users/bharath/Code/devtools/MarkDev/project.yml` | no `Terminal/`, `Workspace/`, `Diagnostics/` paths | yes |
| Release-tool unit tests | `just test-release` | all pass | no |
| Swift suite | `just test-app` | all pass | no (needs pinned Xcode 27) |
| Release contract | `python3 tools/release/project_contract.py -v` | exit 0 | no |
| Aggregate local gate | `just check` | exit 0 | no |
| Spec gate | `just check-specs` | exit 0 | see `specs/README.md` |

## Not Verified Here

No Swift or Xcode test was run. Finder Quick Look delivery, Release-mode editor timing and CI state on `main` were not checked; the first two are unverified by the repository's own account.
