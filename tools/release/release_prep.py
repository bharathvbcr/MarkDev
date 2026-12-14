#!/usr/bin/env python3
"""Automated Release PR preparation and tag-target verification; stdlib only."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import release_metadata  # noqa: E402

CONVENTIONAL_RE = re.compile(
    r"^(?P<type>[a-z]+)(?:\((?P<scope>[^)]+)\))?(?P<breaking>!)?:\s*(?P<desc>.+)$"
)
RELEASE_COMMIT_PREFIXES = (
    "chore(release):",
    "release:",
    "Release v",
)


class ReleasePrepError(Exception):
    """Raised when release preparation or tag verification fails."""


def _git(root, *args, check=True):
    result = subprocess.run(
        ["git", *args],
        cwd=str(root),
        text=True,
        capture_output=True,
        timeout=60,
    )
    if check and result.returncode != 0:
        raise ReleasePrepError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result


def parse_semver(version):
    if release_metadata.SEMVER_RE.fullmatch(version) is None:
        raise ReleasePrepError(f"invalid semantic version: {version!r}")
    major, minor, patch = version.split(".")
    return int(major), int(minor), int(patch)


def format_semver(major, minor, patch):
    return f"{major}.{minor}.{patch}"


def latest_release_tag(root):
    result = _git(root, "tag", "--list", "v*")
    candidates = []
    for line in result.stdout.splitlines():
        tag = line.strip()
        if release_metadata.TAG_RE.fullmatch(tag):
            candidates.append((parse_semver(tag[1:]), tag))
    if not candidates:
        return None
    candidates.sort()
    return candidates[-1][1]


def is_release_commit_subject(subject):
    stripped = subject.strip()
    return any(stripped.startswith(prefix) for prefix in RELEASE_COMMIT_PREFIXES)


def collect_unreleased_commits(root, since_ref):
    rev_range = f"{since_ref}..HEAD" if since_ref else "HEAD"
    result = _git(
        root,
        "log",
        "--no-merges",
        "--format=%H%x1f%s%x1f%b%x1e",
        rev_range,
    )
    commits = []
    for record in result.stdout.split("\x1e"):
        record = record.strip()
        if not record:
            continue
        parts = record.split("\x1f")
        sha = parts[0].strip()
        subject = parts[1].strip() if len(parts) > 1 else ""
        body = parts[2].strip() if len(parts) > 2 else ""
        if not sha or not subject or is_release_commit_subject(subject):
            continue
        commits.append({
            "sha": sha,
            "short_sha": sha[:7],
            "subject": subject,
            "body": body,
        })
    return commits


def first_parent_manifest_tag(root):
    """The release-manifest.json tag at HEAD's first parent, or None when it cannot be read."""
    parent = _git(root, "show", "HEAD^1:release-manifest.json", check=False)
    if parent.returncode != 0:
        return None
    try:
        data = json.loads(parent.stdout)
    except json.JSONDecodeError:
        return None
    if not isinstance(data, dict):
        return None
    tag = data.get("tag")
    return tag if isinstance(tag, str) else None


def tag_exists(root, tag):
    return _git(root, "rev-parse", "--verify", "--quiet", f"refs/tags/{tag}", check=False).returncode == 0


def untagged_release_introduced_by_head(root, manifest):
    """The tag HEAD moved the manifest to, while that tag has not been created yet.

    That is a merged Release PR waiting for tag-release. Its merge commit's subject is
    GitHub's "Merge pull request ...", so the subject guard does not catch it, and the
    commits it releases still look unreleased until the tag exists.
    """
    tag = manifest["tag"]
    if first_parent_manifest_tag(root) in (None, tag):
        return None
    if tag_exists(root, tag):
        return None
    return tag


def head_is_release_commit(root):
    subject = _git(root, "log", "-1", "--format=%s", "HEAD").stdout.strip()
    return is_release_commit_subject(subject)


def compute_next_version(base_version, commits, bump="auto"):
    major, minor, patch = parse_semver(base_version)
    if bump == "major":
        return format_semver(major + 1, 0, 0)
    if bump == "minor":
        return format_semver(major, minor + 1, 0)
    if bump == "patch":
        return format_semver(major, minor, patch + 1)
    if bump != "auto":
        raise ReleasePrepError(f"unsupported bump mode: {bump!r}")

    has_breaking = False
    has_feat = False
    for commit in commits:
        match = CONVENTIONAL_RE.match(commit["subject"])
        if match:
            if match.group("breaking"):
                has_breaking = True
            if match.group("type") == "feat":
                has_feat = True
        if "BREAKING CHANGE:" in commit["body"] or "BREAKING-CHANGE:" in commit["body"]:
            has_breaking = True

    if has_breaking:
        if major == 0:
            return format_semver(0, minor + 1, 0)
        return format_semver(major + 1, 0, 0)
    if has_feat:
        return format_semver(major, minor + 1, 0)
    return format_semver(major, minor, patch + 1)


def draft_release_notes(tag, build, commits, minimum_macos, previous_tag=None):
    version = tag[1:]
    min_macos = minimum_macos.removesuffix(".0")
    archive = f"MarkDev-{version}-macos.zip"
    sections = {
        "Features": [],
        "Fixes": [],
        "Performance": [],
        "Other changes": [],
    }
    for commit in commits:
        subject = commit["subject"]
        short_sha = commit["short_sha"]
        match = CONVENTIONAL_RE.match(subject)
        if match:
            ctype = match.group("type")
            scope = match.group("scope")
            desc = match.group("desc").strip()
            prefix = f"**{scope}:** " if scope else ""
            bullet = f"- {prefix}{desc} (`{short_sha}`)"
            if ctype == "feat":
                sections["Features"].append(bullet)
            elif ctype == "fix":
                sections["Fixes"].append(bullet)
            elif ctype == "perf":
                sections["Performance"].append(bullet)
            else:
                sections["Other changes"].append(bullet)
        else:
            sections["Other changes"].append(f"- {subject} (`{short_sha}`)")

    lines = [
        f"# MarkDev {tag}",
        "",
        f"Version {version}, build {build}. Universal macOS release (`arm64` and `x86_64`) for **macOS {min_macos} or later**.",
        "",
        "## Changes",
        "",
    ]
    any_section = False
    for title, bullets in sections.items():
        if not bullets:
            continue
        any_section = True
        lines.append(f"### {title}")
        lines.append("")
        lines.extend(bullets)
        lines.append("")
    if not any_section:
        lines.append("- Maintenance release.")
        lines.append("")

    lines.extend([
        "## Download and verification",
        "",
        f"Download `{archive}` for **Apple silicon and Intel Macs running macOS {min_macos} or later**. "
        f"Automated builds are ad-hoc signed and not notarized.",
        "",
        "Verify the archive checksum before extracting:",
        "",
        "```sh",
        f"shasum -a 256 -c {archive}.sha256",
        "```",
        "",
    ])
    if previous_tag:
        lines.append(
            f"[Full changelog](https://github.com/{release_metadata.REPO_SLUG}/compare/{previous_tag}...{tag})"
        )
        lines.append("")
    return "\n".join(lines)


def update_project_yml(root, version, build):
    path = Path(root) / "project.yml"
    source = path.read_text(encoding="utf-8")
    source, v_count = re.subn(
        r'(?m)^(\s*MARKETING_VERSION:\s*")[^"\n]+(")',
        rf"\g<1>{version}\g<2>",
        source,
    )
    source, b_count = re.subn(
        r'(?m)^(\s*CURRENT_PROJECT_VERSION:\s*")[^"\n]+(")',
        rf"\g<1>{build}\g<2>",
        source,
    )
    if v_count != 1 or b_count != 1:
        raise ReleasePrepError(
            f"failed to update project.yml cleanly (MARKETING_VERSION={v_count}, CURRENT_PROJECT_VERSION={b_count})"
        )
    path.write_text(source, encoding="utf-8")


def update_cargo_toml(root, version):
    path = Path(root) / "core/Cargo.toml"
    source = path.read_text(encoding="utf-8")
    match = re.search(
        r"(?ms)(^\[workspace\.package\]\s*\n)(?P<body>.*?)(?=^\[|\Z)",
        source,
    )
    if match is None:
        raise ReleasePrepError("missing [workspace.package] section in core/Cargo.toml")
    body, count = re.subn(
        r'(?m)^(\s*version\s*=\s*")[^"\n]+(")',
        rf"\g<1>{version}\g<2>",
        match.group("body"),
        count=1,
    )
    if count != 1:
        raise ReleasePrepError("failed to update [workspace.package] version in core/Cargo.toml")
    updated = source[:match.start("body")] + body + source[match.end("body"):]
    path.write_text(updated, encoding="utf-8")


def update_releases_readme_for_prep(root, tag, build, minimum_macos):
    path = Path(root) / "docs/releases/README.md"
    lines = path.read_text(encoding="utf-8").splitlines()
    new_row = (
        f"| [{tag}]({tag}.md) | Release PR prepared (build {build}); pending merge and publication "
        f"| Universal (`arm64` and `x86_64`), macOS {minimum_macos.removesuffix('.0')}+, automated release notes |"
    )
    updated = []
    replaced = False
    for line in lines:
        if line.startswith(f"| [{tag}]({tag}.md) |"):
            updated.append(new_row)
            replaced = True
        else:
            updated.append(line)
    if not replaced:
        rebuilt = []
        inserted = False
        for line in updated:
            rebuilt.append(line)
            if line.startswith("| --- |") and not inserted:
                rebuilt.append(new_row)
                inserted = True
        if not inserted:
            raise ReleasePrepError("docs/releases/README.md is missing its version table")
        updated = rebuilt
    path.write_text("\n".join(updated) + "\n", encoding="utf-8")


def plan_release(root, bump="auto"):
    root = Path(root)
    manifest = release_metadata.validate_release_manifest(
        release_metadata.load_json_file(root / "release-manifest.json", "release-manifest.json")
    )
    prev_tag = latest_release_tag(root)
    commits = collect_unreleased_commits(root, prev_tag)
    if prev_tag is not None:
        base_version = max(
            (parse_semver(prev_tag[1:]), prev_tag[1:]),
            (parse_semver(manifest["version"]), manifest["version"]),
        )[1]
    else:
        base_version = manifest["version"]
    next_version = compute_next_version(base_version, commits, bump=bump)
    next_tag = f"v{next_version}"
    next_build = manifest["build"] + 1
    pending_tag = untagged_release_introduced_by_head(root, manifest)
    should_prep = bool(commits) and not head_is_release_commit(root) and pending_tag is None
    return {
        "should_prepare": should_prep,
        "pending_release_tag": pending_tag,
        "previous_tag": prev_tag,
        "current_version": manifest["version"],
        "current_build": manifest["build"],
        "next_version": next_version,
        "next_tag": next_tag,
        "next_build": next_build,
        "commit_count": len(commits),
        "commits": commits,
    }


def prepare_release(root, bump="auto", force=False):
    root = Path(root)
    plan = plan_release(root, bump=bump)
    if not plan["should_prepare"] and not force:
        return {**plan, "prepared": False}

    manifest_path = root / "release-manifest.json"
    manifest = release_metadata.validate_release_manifest(
        release_metadata.load_json_file(manifest_path, "release-manifest.json")
    )
    next_version = plan["next_version"]
    next_tag = plan["next_tag"]
    next_build = plan["next_build"]

    manifest["version"] = next_version
    manifest["build"] = next_build
    manifest["tag"] = next_tag
    release_metadata.validate_release_manifest(manifest)
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    update_project_yml(root, next_version, next_build)
    update_cargo_toml(root, next_version)
    release_metadata.update_cargo_lock_workspace_versions(root, next_version)

    notes_path = root / "docs/releases" / f"{next_tag}.md"
    notes_path.parent.mkdir(parents=True, exist_ok=True)
    notes_path.write_text(
        draft_release_notes(
            next_tag,
            next_build,
            plan["commits"],
            manifest["minimum_macos"],
            previous_tag=plan["previous_tag"],
        ),
        encoding="utf-8",
    )
    update_releases_readme_for_prep(root, next_tag, next_build, manifest["minimum_macos"])
    release_metadata.sync_website_files(root)
    release_metadata.validate_repository_consistency(root)

    return {
        "prepared": True,
        "tag": next_tag,
        "version": next_version,
        "build": next_build,
        "previous_tag": plan["previous_tag"],
        "commit_count": plan["commit_count"],
        "notes_path": str(notes_path.relative_to(root)),
    }


def verify_tag_target(root):
    root = Path(root)
    manifest, _ = release_metadata.validate_repository_consistency(root)
    tag = manifest["tag"]
    parent_tag = first_parent_manifest_tag(root)
    if parent_tag is None:
        raise ReleasePrepError(
            "cannot read release-manifest.json at HEAD's first parent; "
            "a release tag is only created for a merge that changes it"
        )
    if parent_tag == tag:
        raise ReleasePrepError(
            f"HEAD did not change the release-manifest.json tag ({tag} at its first parent too); "
            "refusing to tag a merge that is not a Release PR"
        )
    notes_path = root / "docs/releases" / f"{tag}.md"
    if not notes_path.is_file() or not notes_path.read_text(encoding="utf-8").strip():
        raise ReleasePrepError(f"missing or empty release notes: {notes_path}")
    head_commit = _git(root, "rev-parse", "HEAD").stdout.strip()
    existing = _git(root, "rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}", check=False)
    if existing.returncode == 0:
        tagged_commit = existing.stdout.strip()
        if tagged_commit == head_commit:
            status = "already_tagged"
        else:
            raise ReleasePrepError(
                f"tag {tag} already exists on {tagged_commit}, refusing to move it to {head_commit}"
            )
    else:
        status = "ready"
    return {
        "status": status,
        "tag": tag,
        "version": manifest["version"],
        "build": manifest["build"],
        "commit": head_commit,
        "notes_path": str(notes_path.relative_to(root)),
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    plan_parser = subparsers.add_parser("plan", help="Compute the next release version and check whether a Release PR is needed")
    plan_parser.add_argument("--bump", choices=["auto", "patch", "minor", "major"], default="auto")

    prep_parser = subparsers.add_parser("prepare", help="Update manifests, Cargo.lock, release notes, and website metadata for a Release PR")
    prep_parser.add_argument("--bump", choices=["auto", "patch", "minor", "major"], default="auto")
    prep_parser.add_argument("--force", action="store_true", help="Prepare even if no unreleased commits were detected")

    subparsers.add_parser("verify-tag-target", help="Validate repository metadata before creating an annotated release tag")

    args = parser.parse_args(argv)
    try:
        if args.command == "plan":
            result = plan_release(Path("."), bump=args.bump)
            summary = {k: v for k, v in result.items() if k != "commits"}
            print(json.dumps(summary, indent=2))
        elif args.command == "prepare":
            result = prepare_release(Path("."), bump=args.bump, force=args.force)
            print(json.dumps(result, indent=2))
        elif args.command == "verify-tag-target":
            result = verify_tag_target(Path("."))
            print(json.dumps(result, indent=2))
    except (ReleasePrepError, release_metadata.MetadataError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
