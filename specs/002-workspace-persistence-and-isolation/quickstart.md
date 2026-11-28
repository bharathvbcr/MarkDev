# Quickstart: 002 - Workspace, Persistence and Isolation

## Verification Commands

Validate this specification:

```bash
devcouncil spec validate 002-workspace-persistence-and-isolation --strict --json --project-root /Users/bharath/Code/devtools/MarkDev
```

Run the release-tool unit tests (pure Python, no Xcode; not run during authoring):

```bash
just -f /Users/bharath/Code/devtools/MarkDev/justfile test-release
```

Run the Swift suite (needs the pinned Xcode and builds the Rust core first; not run during authoring):

```bash
just -f /Users/bharath/Code/devtools/MarkDev/justfile test-app
```

Run one Swift test class:

```bash
just -f /Users/bharath/Code/devtools/MarkDev/justfile test-app MarkDevKitTests/WorkspaceSaveConcurrencyTests
```

Run the aggregate local gate, which includes the specification gate:

```bash
just -f /Users/bharath/Code/devtools/MarkDev/justfile check
```

Check whether a built app's Quick Look extension is registered (registration is not delivery):

```bash
just -f /Users/bharath/Code/devtools/MarkDev/justfile preview-status
```
