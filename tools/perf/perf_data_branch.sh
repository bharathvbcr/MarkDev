#!/usr/bin/env bash
# Read and append the performance history kept on the `perf-data` branch.
#
#   perf_data_branch.sh fetch DIR                    extract the branch into DIR
#   perf_data_branch.sh publish MESSAGE SNAPSHOT...  append snapshots and push
#
# `fetch` succeeds without creating DIR when origin has no such branch, and
# fails on anything else, so an outage never reads as "no history yet".
#
# Runs in the current repository. GITHUB_TOKEN, when set, authenticates to
# origin; the branch is publicly readable, so `fetch` works without it.
set -euo pipefail

branch=perf-data
tools=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$tools/../.." && pwd)

remote_git() {
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    git -c "http.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')" "$@"
  else
    git "$@"
  fi
}

# Fetches the branch and returns 0, or returns 1 when origin does not have it.
fetch_branch() {
  local status=0
  # --exit-code makes 2 mean "reached origin, no such branch".
  remote_git ls-remote --exit-code --heads origin "refs/heads/$branch" >/dev/null || status=$?
  if [ "$status" -eq 2 ]; then
    return 1
  elif [ "$status" -ne 0 ]; then
    echo "::error::could not ask origin for the $branch branch (git exit $status); performance history is unknown, not empty"
    exit 1
  fi
  if ! remote_git fetch --depth=1 origin "+refs/heads/$branch:refs/remotes/origin/$branch"; then
    echo "::error::origin has a $branch branch but fetching it failed"
    exit 1
  fi
}

fetch() {
  local destination=$1
  if ! fetch_branch; then
    echo "::notice::origin has no $branch branch yet, so there is no recorded performance history"
    return 0
  fi
  mkdir -p "$destination"
  git archive "origin/$branch" | tar -x -C "$destination"
  echo "extracted $branch history into $destination"
}

publish() {
  local message=$1 snapshot
  shift
  local snapshots=()
  for snapshot in "$@"; do
    if [ -f "$snapshot" ]; then
      snapshots+=("$snapshot")
    else
      echo "::warning::no snapshot to record at $snapshot; its benchmark did not finish"
    fi
  done
  if [ "${#snapshots[@]}" -eq 0 ]; then
    echo "::error::no benchmark produced a snapshot, so nothing was recorded"
    exit 1
  fi

  worktree=$(mktemp -d)
  trap 'rm -rf "$worktree"; git worktree prune' EXIT
  if fetch_branch; then
    git worktree add --detach "$worktree" "origin/$branch"
  else
    echo "::notice::creating the $branch branch"
    git worktree add --orphan -b "$branch" "$worktree"
  fi

  for snapshot in "${snapshots[@]}"; do
    python3 "$tools/trend_store.py" append \
      --perf-data-dir "$worktree" \
      --baseline "$repo/contracts/perf/baseline.json" \
      --snapshot "$snapshot"
  done

  git -C "$worktree" add snapshots index.json dashboard/index.html
  git -C "$worktree" \
    -c user.name="github-actions[bot]" \
    -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit -m "$message"
  remote_git -C "$worktree" push origin "HEAD:refs/heads/$branch"
}

# Called as plain commands: inside a `||` or `if`, bash ignores `set -e`.
if [ "${1:-}" = fetch ] && [ "$#" -eq 2 ]; then
  fetch "$2"
elif [ "${1:-}" = publish ] && [ "$#" -ge 3 ]; then
  shift
  publish "$@"
else
  echo "usage: $0 fetch DIR | publish MESSAGE SNAPSHOT..." >&2
  exit 2
fi
