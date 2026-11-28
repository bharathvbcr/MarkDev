# Technical Research & Alternatives

## 1. Options Evaluated

- **Preview as the editor in reading mode versus a second renderer.** A flattening `PreviewRenderer` was deleted because deleting hidden syntax lost tables, rules and task items; the extension now compiles the canonical sources under `MARKDEV_QUICKLOOK` (`CLAUDE.md`, "Preview: Quick Look and hold-Space"; `project.yml`).
- **One terminal per window with the pty owned above the view.** Moving the terminal between drawer and inspector must not restart a shell, so `TerminalSessions` and `TerminalProcessHost` own the process and `LiveShells` ends survivors on quit (`app/MarkDevKit/Terminal/`).
- **`manvi run`, not `manvi serve`.** The stdio host plane is advisory and would force MarkDev to reimplement the agent loop and policy ladder (`CLAUDE.md`, "The local harness").
- **Descriptor-bound save publication with an indeterminate state** instead of treating an uncertain publish as success (`docs/architecture.md` section 5; `app/MarkDevKit/Workspace/LocalDocumentIO.swift`).
- **Window-level file opens through `application(_:open:)` and `DocumentInbox`**, not `onOpenURL`, because Launch Services delivers file opens before any window exists (`CLAUDE.md`, "Gotchas").

## 2. Benchmarks & Memory Impact

- `app/Tests/EditorPerformanceTests.swift` gates debug-build keystroke and caret work against budgets loose enough to survive contention and tight enough to fail on work that grows with the document; `docs/performance.md` lists 14.0 ms and 0.6 ms as historical samples from one machine, which this specification does not re-measure.
- Bounds are by constant: harness transcript 4 MiB, buffered stdout 512 KiB, 20,000 events (`app/MarkDevKit/Harness/HarnessRun.swift`); session JSON 1 MiB and 256 documents (`app/MarkDevKit/Workspace/SessionState.swift`); split layout 16 panes (`app/MarkDevKit/Splits/SplitLayout.swift`).

## 3. Navigation Evidence

- DevMap: `devmap status` reported a built index (generation 127) with exported artifacts three generations behind (`artifacts.current: false`). Swift paths, type names and tests were confirmed with `rg` and direct reads, not graph queries; that is a recorded gap.
- Waylode Insights MCP tools were not available to this authoring session. `git status --porcelain` showed one worktree (`main`) and twelve dirty files from other sessions (brand and website work, `README.md`, `docs/getting-started.md`, `tools/icongen/main.swift`, and `justfile`, which gained a `brand` recipe). This specification adds one recipe to that same `justfile` and touches none of the others.

## 4. Unverified

- **No Swift or Xcode test was run** during authoring; the 1,991 figure counts `func test` declarations only.
- **Quick Look delivery** for any user beyond a development machine is unverified by the repository's own account.
- **Release-mode Swift performance** is unverified (`docs/performance.md`).
- **The latest CI state** on `main` was not checked.
- **Harness behaviour against a real `manvi` run** was not exercised; `HarnessTests` use fixtures and a stub subprocess.
- **Apple Intelligence behaviour** (`app/MarkDevKit/Intelligence/`, `IntelligenceLiveTests`) depends on device availability and was not exercised.
- **`docs/getting-started.md` and the website** carry uncommitted edits from another session; their final content was not read for this specification.
