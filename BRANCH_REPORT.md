# Branch consolidation report

Date: 2026-12-01. Repository: `/Users/bharath/Code/devtools/MarkDev`. Work was local. Nothing was pushed, merged, or deleted.

## Inventory

GitPulse insights (`gitpulse_insights`, served by the app, `ok` on worktrees, changes, collisions, and live-agent kinds) and `gitpulse_collision_risk`:

| Worktree | Branch | Dirty | Live session |
| --- | --- | --- | --- |
| `/Users/bharath/Code/devtools/MarkDev` | `main` @ `793f420` | 0 files | DevCouncil MCP, pid 88733, up about 15h. Not an editor with uncommitted work. |
| `/private/tmp/claude-501/-Users-bharath-Code-devtools-GitPulse/1c3842a3-3530-4539-80f7-92d05812c544/scratchpad/markdev-pulldown` | `sec/pulldown-floor` @ `2703172` | 0 files | Claude session `1c3842a3-3530-4539-80f7-92d05812c544`, pids 48013 and 48060, up about 12h, model Opus. |

Collision scan: `ok: true`, 2 worktrees scanned, 0 unscanned, 0 overlapping dirty files, 0 shared-worktree dirty files. Two observed file claims from session `1c3842a3` name `core/Cargo.toml` and `core/crates/markdev-md/src/parse.rs` on the pulldown worktree. The worktree is clean, so those edits are already in `2703172`.

Insights did not list the Claude process under `agents.live` (claude sessions: 0, `ok: true`). `ps` did. The process table is the evidence that the session is still running. Ledger catch-up was truncated (`97` of `4144` transcripts read); that facet is incomplete, not a clean history. DevMap could not open: the store is schema 30 and this `devmap` reads schema 29. No impact ordering was available. No merge was attempted, so that gap did not hide a collision between branches.

No worktree is dirty. No stash. No GitPulse task is `in_progress`. The 13 board tasks are `backlog` except `ft-ec2d3064485ffe986d0d56af529c7117` ("Render vectors/diagrams off the main actor"), which is `review`. That work is already on `main` (`924e80c`, `793f420`). No task is bound to `sec/pulldown-floor`.

### Local branches

| Branch | Ahead of main | Behind main | Last commit | Author | Merged into main | Worktree | Dirty | Live agent | Task | Class |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `main` | 0 | 0 | 2026-11-30 16:57 -0700 `793f420` feat(editor): rasterise vectors and diagrams off the main actor | BHARATH CHANDRA VADDARAM | yes (it is main) | this checkout | no | DevCouncil MCP pid 88733 | raster task is `review`, already contained | keep: main |
| `sec/pulldown-floor` | 1 | 0 | 2026-12-01 06:45 -0700 `2703172` fix(deps): require pulldown-cmark 0.13.6 (RUSTSEC-2026-0433) and guard nested wikilink parse time | BHARATH CHANDRA VADDARAM | no. `git cherry -v main sec/pulldown-floor` marks `2703172` as `+` (not equivalent to anything on main). Merge base is `793f420`. | pulldown scratchpad, clean | no | Claude session `1c3842a3` still running | none | **in use** |

`git branch --merged main` lists only `main`.

Remote deletion was not requested. Remote-tracking refs, for the record, not as deletion candidates:

| Remote ref | Relationship | Class |
| --- | --- | --- |
| `origin/main` @ `458135f` | local `main` is 2 commits ahead, 0 behind. Not pushed. | keep |
| `origin/backup/mac-2026-11-18` @ `53c18fc` | ancestor of `main` (`git merge-base --is-ancestor` exit 0) | keep: remote, and not asked to delete |
| `origin/HEAD` | points at `origin/main` | keep |

Tags `v0.0.1` through `v0.0.5` and `refs/archive/releases/v0.0.3-original-20260829` stay. Older backup refs from 2026-11-26 and 2026-11-27 stay.

### Classification review

This session cannot launch Fable or Opus. The models available here are Composer 2.5, Composer 2.5 Fast, Grok 4.5, Grok 4.6, and Grok 4.7. Nothing was sent to a substitute and called a Fable or Opus review.

There is no ambiguous branch. `sec/pulldown-floor` is in use because a live process still owns the worktree, which the rule marks hands-off. It would otherwise be mergeable: one unique commit, fast-forward from current `main`. It is not superseded.

## Backup

Taken before any other write. Nothing was deleted, so these refs are a snapshot rather than a tombstone.

| Ref | Commit |
| --- | --- |
| `refs/backup/2026-12-01/main` | `793f4208984453ecdffd07e99be8a3477bf97191` |
| `refs/backup/2026-12-01/sec/pulldown-floor` | `27031726afed56d49f9e224f001b368b8efe9923` |

Bundle, outside the repo, verified with `git bundle verify`. It records a complete history and contains 19 refs, including both heads, the backup refs above, remotes, tags, and the pulldown worktree HEAD.

`/Users/bharath/Code/devtools/markdev-branch-backup-2026-12-01.bundle` (2.8 MB)

GitPulse reported that its pre-op snapshot did not run because the app was not answering that hook. The bundle and the backup refs are the copies this run made.

## Pending work

No dirty worktree. Nothing to commit.

## Merges

None. `sec/pulldown-floor` was not merged because session `1c3842a3` is still running in its worktree.

No conflicts. No resolution to review.

## Deleted

None. No worktree was removed.

## Kept

| Branch | Reason |
| --- | --- |
| `main` | The default branch. Also checked out here, with the DevCouncil MCP process attached. Two local commits are not on `origin/main`. |
| `sec/pulldown-floor` | Checked out by live Claude session `1c3842a3` (pids 48013, 48060). Its one commit is not on main. Hands off until that session is gone and the worktree is clean. |
| `origin/main`, `origin/backup/mac-2026-11-18`, tags, archive and older backup refs | Remotes and release history. Remote deletion was not requested. |

## Blocked

| Item | What is needed |
| --- | --- |
| Merge and delete `sec/pulldown-floor` | The Claude session has to exit, and the pulldown worktree has to still be clean. Then `git merge --ff-only sec/pulldown-floor` from `main` (it is exactly one commit ahead), then `git worktree remove` on the scratchpad path, then `git branch -d sec/pulldown-floor`. Do not use `-D`. |
| `just ci-local` on `main` | Failed in under a second, before tests: `verify-core-toolchain` wants `just 1.58.0` and this machine has `just 1.59.0` (`/opt/homebrew/bin/just` only). The pin was not changed. Install or select `just 1.58.0` and rerun `just ci-local`. This is not evidence that the tree is green or red. |

## Verify

- `git fsck` exited 0. It reported dangling commits, trees, and tags (unreachable objects). It did not report a broken object or a bad ref.
- Heads after this run are unchanged: `main` `793f420`, `sec/pulldown-floor` `2703172`, and the pulldown worktree is still on `sec/pulldown-floor`.
- Insights after the backup still shows both worktrees, the main checkout clean, and the DevCouncil MCP session on `main`. The Claude process was confirmed again only via `ps`, not via `agents.live`.

## Restore

Nothing was deleted. If a backup ref is needed later:

```bash
git checkout -B sec/pulldown-floor refs/backup/2026-12-01/sec/pulldown-floor
git checkout -B main refs/backup/2026-12-01/main
```

To restore every ref in the bundle into a new directory, without touching this checkout:

```bash
git clone /Users/bharath/Code/devtools/markdev-branch-backup-2026-12-01.bundle markdev-restored
```
