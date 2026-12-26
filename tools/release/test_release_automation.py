"""Unit and contract tests for automated Release PRs, version metadata, and static site rendering."""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[2]
TOOLS_RELEASE = REPO / "tools/release"
if str(TOOLS_RELEASE) not in sys.path:
    sys.path.insert(0, str(TOOLS_RELEASE))

import release  # noqa: E402
import release_metadata  # noqa: E402
import release_prep  # noqa: E402

TOOLS_DOCS = REPO / "tools/docs"
if str(TOOLS_DOCS) not in sys.path:
    sys.path.insert(0, str(TOOLS_DOCS))

import check_site  # noqa: E402

REPO_MANIFEST = json.loads((REPO / "release-manifest.json").read_text(encoding="utf-8"))
# The release every fixture repository starts at. Fixed, so that the versions the
# tests expect next do not depend on the release this checkout is at.
FIXTURE_MANIFEST = {
    **REPO_MANIFEST,
    "version": "0.0.5",
    "build": 11,
    "tag": "v0.0.5",
    "published": {
        "version": "0.0.5",
        "tag": "v0.0.5",
        "build": 11,
        "published_at": "2026-12-15",
        "minimum_macos": "15.0",
        "architectures": ["arm64", "x86_64"],
        "signature": "ad-hoc",
        "hardened_runtime": False,
        "notarized": False,
        "release_url": "https://github.com/bharathvbcr/MarkDev/releases/tag/v0.0.5",
        "download_url": "https://github.com/bharathvbcr/MarkDev/releases/download/v0.0.5/MarkDev-0.0.5-macos.zip",
        "archive": "MarkDev-0.0.5-macos.zip",
    },
}


@contextmanager
def chdir(path):
    previous = Path.cwd()
    os.chdir(path)
    try:
        yield
    finally:
        os.chdir(previous)


def _git(root, *args):
    subprocess.run(
        ["git", *args],
        cwd=str(root),
        check=True,
        text=True,
        capture_output=True,
    )


def _create_fixture_repo(root):
    root = Path(root)
    _git(root, "init", "-b", "main")
    _git(root, "config", "user.name", "Test Maintainer")
    _git(root, "config", "user.email", "maintainer@example.com")

    version = FIXTURE_MANIFEST["version"]
    build = FIXTURE_MANIFEST["build"]
    (root / "project.yml").write_text(
        f'name: MarkDev\nsettings:\n  base:\n    MARKETING_VERSION: "{version}"\n'
        f'    CURRENT_PROJECT_VERSION: "{build}"\n',
        encoding="utf-8",
    )
    (root / "core").mkdir()
    (root / "core/Cargo.toml").write_text(
        f'[workspace]\nmembers = ["."]\n\n[workspace.package]\nversion = "{version}"\nedition = "2021"\n',
        encoding="utf-8",
    )
    lock_blocks = "\n".join(
        f'[[package]]\nname = "{crate}"\nversion = "{version}"\n'
        for crate in release_metadata.WORKSPACE_CRATE_NAMES
    )
    (root / "core/Cargo.lock").write_text(f"version = 4\n\n{lock_blocks}", encoding="utf-8")

    (root / "docs/releases").mkdir(parents=True)
    shutil.copy(REPO / "docs/releases/README.md", root / "docs/releases/README.md")
    notes = f"docs/releases/{FIXTURE_MANIFEST['tag']}.md"
    shutil.copy(REPO / notes, root / notes)
    (root / "release-manifest.json").write_text(
        json.dumps(FIXTURE_MANIFEST, indent=2) + "\n", encoding="utf-8")

    (root / "website").mkdir()
    shutil.copy(REPO / "website/index.html", root / "website/index.html")
    release_metadata.sync_website_files(root)

    _git(root, "add", ".")
    _git(root, "commit", "-m", "chore: initial fixture")
    _git(root, "tag", "-a", "v0.0.4", "-m", "v0.0.4")
    return root


def assert_release_metadata_consistent(case, root):
    """The contracts every checkout must satisfy, derived from its own release-manifest.json.

    A Release PR moves the version, build, and tag forward, so none of them may be spelled
    out here: an expectation written as a literal fails the first Release PR the bot opens.
    """
    root = Path(root)
    on_disk = json.loads((root / "release-manifest.json").read_text(encoding="utf-8"))
    manifest, website_data = release_metadata.validate_repository_consistency(root)
    case.assertEqual(manifest, on_disk)
    case.assertEqual(manifest["tag"], f"v{manifest['version']}")
    case.assertEqual(manifest["architectures"], ["arm64", "x86_64"])
    case.assertEqual(website_data["source"]["tag"], manifest["tag"])
    case.assertEqual(website_data["source"]["build"], manifest["build"])
    case.assertEqual(website_data["published"]["tag"], manifest["published"]["tag"])
    case.assertEqual(
        website_data["published"]["architecture_label"],
        release_metadata.architecture_label(manifest["published"]["architectures"]),
    )
    case.assertTrue((root / f"docs/releases/{manifest['tag']}.md").is_file())

    index_html = (root / "website/index.html").read_text(encoding="utf-8")
    case.assertEqual(
        index_html,
        release_metadata.render_website_index(index_html, website_data),
    )
    site_errors = []
    check_site.check_release_metadata(site_errors, root=root)
    case.assertEqual(site_errors, [])


class ReleaseMetadataSchemaTests(unittest.TestCase):
    def test_repository_manifests_and_website_are_consistent(self):
        assert_release_metadata_consistent(self, REPO)

    def test_a_release_updates_every_crate_of_the_workspace(self):
        # One left behind in Cargo.lock makes every `cargo --locked` build fail.
        manifests = [REPO / "core/Cargo.toml", *(REPO / "core/crates").glob("*/Cargo.toml")]
        names = [
            re.search(r'(?ms)^\[package\]\nname = "([^"]+)"', path.read_text(encoding="utf-8"))[1]
            for path in manifests
        ]
        self.assertEqual(sorted(names), sorted(release_metadata.WORKSPACE_CRATE_NAMES))

    def test_metadata_contracts_still_hold_on_the_bots_release_pr(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            (root / "fix.txt").write_text("fix\n", encoding="utf-8")
            _git(root, "add", "fix.txt")
            _git(root, "commit", "-m", "fix(editor): keep the caret visible")

            result = release_prep.prepare_release(root, bump="auto")

            self.assertTrue(result["prepared"])
            self.assertNotEqual(result["tag"], FIXTURE_MANIFEST["tag"])
            assert_release_metadata_consistent(self, root)

    def test_flags_release_docs_that_treat_the_unreleased_tag_as_existing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            (root / "fix.txt").write_text("fix\n", encoding="utf-8")
            _git(root, "add", "fix.txt")
            _git(root, "commit", "-m", "fix(editor): keep the caret visible")
            tag = release_prep.prepare_release(root, bump="auto")["tag"]
            self.assertEqual(release_metadata.unreleased_tag_reference_errors(root), [])
            notes = root / f"docs/releases/{tag}.md"
            notes.write_text(notes.read_text(encoding="utf-8") + f"\nChanges after tag `{tag}`.\n", encoding="utf-8")

            errors = release_metadata.unreleased_tag_reference_errors(root)
            self.assertEqual(errors, [f"docs/releases/{tag}.md: references nonexistent Git tag {tag}"])
            site_errors = []
            check_site.check_release_metadata(site_errors, root=root)
            self.assertEqual(site_errors, errors)

    def test_rejects_mismatched_tag_and_version(self):
        manifest = json.loads((REPO / "release-manifest.json").read_text(encoding="utf-8"))
        manifest["tag"] = "v9.9.9"
        with self.assertRaises(release_metadata.MetadataError):
            release_metadata.validate_release_manifest(manifest)

    def test_rejects_published_build_exceeding_current_build(self):
        manifest = json.loads((REPO / "release-manifest.json").read_text(encoding="utf-8"))
        manifest["published"]["build"] = manifest["build"] + 1
        with self.assertRaises(release_metadata.MetadataError):
            release_metadata.validate_release_manifest(manifest)

    def test_rejects_website_release_json_drift(self):
        manifest = json.loads((REPO / "release-manifest.json").read_text(encoding="utf-8"))
        website_data = release_metadata.build_website_release_metadata(manifest)
        website_data["source"]["version"] = "0.0.9"
        with self.assertRaises(release_metadata.MetadataError):
            release_metadata.validate_website_release_metadata(website_data, manifest=manifest)

    def test_render_website_index_for_up_to_date_universal_release(self):
        manifest = json.loads((REPO / "release-manifest.json").read_text(encoding="utf-8"))
        manifest["version"] = "0.1.0"
        manifest["build"] = 12
        manifest["tag"] = "v0.1.0"
        manifest["published"] = {
            "version": "0.1.0",
            "tag": "v0.1.0",
            "build": 12,
            "published_at": "2026-12-13",
            "minimum_macos": "26.0",
            "architectures": ["arm64", "x86_64"],
            "signature": "ad-hoc",
            "hardened_runtime": False,
            "notarized": False,
            "release_url": "https://github.com/bharathvbcr/MarkDev/releases/tag/v0.1.0",
            "download_url": "https://github.com/bharathvbcr/MarkDev/releases/download/v0.1.0/MarkDev-0.1.0-macos.zip",
            "archive": "MarkDev-0.1.0-macos.zip",
        }
        website_data = release_metadata.build_website_release_metadata(manifest)
        index_html = (REPO / "website/index.html").read_text(encoding="utf-8")
        rendered = release_metadata.render_website_index(index_html, website_data)
        self.assertIn("Download v0.1.0", rendered)
        self.assertIn("<strong>v0.1.0, Universal (Apple silicon and Intel)</strong>", rendered)
        self.assertIn("December 13, 2026", rendered)
        self.assertNotIn("newer features may require a source build", rendered)
        self.assertIn("universal (Apple silicon and Intel)", rendered)


class ReleasePrepTests(unittest.TestCase):
    def test_prepare_release_updates_all_manifests_and_drafts_notes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            (root / "feature.txt").write_text("new feature\n", encoding="utf-8")
            _git(root, "add", "feature.txt")
            _git(root, "commit", "-m", "feat(editor): add live preview callout folding")
            (root / "fix.txt").write_text("bug fix\n", encoding="utf-8")
            _git(root, "add", "fix.txt")
            _git(root, "commit", "-m", "fix(html): sanitize malformed links")

            result = release_prep.prepare_release(root, bump="auto")
            self.assertTrue(result["prepared"])
            self.assertEqual(result["version"], "0.1.0")
            self.assertEqual(result["tag"], "v0.1.0")
            self.assertEqual(result["build"], 12)
            self.assertEqual(result["previous_tag"], "v0.0.4")
            self.assertEqual(result["commit_count"], 2)

            manifest, website_data = release_metadata.validate_repository_consistency(root)
            self.assertEqual(manifest["version"], "0.1.0")
            self.assertEqual(manifest["build"], 12)
            self.assertEqual(website_data["source"]["version"], "0.1.0")
            # Preparing a release must leave the published record alone.
            self.assertEqual(manifest["published"], FIXTURE_MANIFEST["published"])
            self.assertEqual(website_data["published"]["version"], "0.0.5")

            notes = (root / "docs/releases/v0.1.0.md").read_text(encoding="utf-8")
            self.assertIn("# MarkDev v0.1.0", notes)
            self.assertIn("build 12", notes)
            self.assertIn("### Features", notes)
            self.assertIn("callout folding", notes)
            self.assertIn("### Fixes", notes)
            self.assertIn("sanitize malformed links", notes)
            self.assertIn("compare/v0.0.4...v0.1.0", notes)

            readme = (root / "docs/releases/README.md").read_text(encoding="utf-8")
            self.assertIn("| [v0.1.0](v0.1.0.md) | Release PR prepared (build 12)", readme)

            # Verify tag target check passes before tagging
            tag_check = release_prep.verify_tag_target(root)
            self.assertEqual(tag_check["status"], "ready")
            self.assertEqual(tag_check["tag"], "v0.1.0")

            # After committing and tagging, verify_tag_target reports already_tagged
            _git(root, "add", ".")
            _git(root, "commit", "-m", "chore(release): prepare v0.1.0 (build 12)")
            _git(root, "tag", "-a", "v0.1.0", "-m", "MarkDev v0.1.0 (build 12)")
            tag_check_after = release_prep.verify_tag_target(root)
            self.assertEqual(tag_check_after["status"], "already_tagged")

            # No new commits since v0.1.0 -> should_prepare is False (no loop!)
            plan_after = release_prep.plan_release(root)
            self.assertFalse(plan_after["should_prepare"])
            self.assertEqual(plan_after["commit_count"], 0)

    def test_patch_bump_for_fix_only_commits(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            (root / "fix.txt").write_text("fix\n", encoding="utf-8")
            _git(root, "add", "fix.txt")
            _git(root, "commit", "-m", "fix(core): handle empty table cells")

            plan = release_prep.plan_release(root, bump="auto")
            self.assertTrue(plan["should_prepare"])
            self.assertEqual(plan["next_version"], "0.0.6")
            self.assertEqual(plan["next_build"], 12)

    def test_merging_the_release_pr_does_not_open_the_next_one(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            (root / "feature.txt").write_text("feature\n", encoding="utf-8")
            _git(root, "add", "feature.txt")
            _git(root, "commit", "-m", "feat(editor): fold callouts")
            _git(root, "checkout", "-b", "release/next")
            tag = release_prep.prepare_release(root, bump="auto")["tag"]
            _git(root, "add", ".")
            _git(root, "commit", "-m", f"chore(release): prepare {tag} (build 12)")
            _git(root, "checkout", "main")
            # GitHub's merge commit subject passes the workflow's chore(release): guard.
            _git(root, "merge", "--no-ff", "-m", "Merge pull request #12 from bharathvbcr/release/next", "release/next")

            plan = release_prep.plan_release(root, bump="auto")
            self.assertFalse(plan["should_prepare"])
            self.assertEqual(plan["pending_release_tag"], tag)
            self.assertFalse(release_prep.prepare_release(root, bump="auto")["prepared"])

            # Once the tag exists, the next change to main is a release candidate again.
            _git(root, "tag", "-a", tag, "-m", tag)
            (root / "next.txt").write_text("next\n", encoding="utf-8")
            _git(root, "add", "next.txt")
            _git(root, "commit", "-m", "fix(editor): keep the caret visible")
            plan_next = release_prep.plan_release(root, bump="auto")
            self.assertTrue(plan_next["should_prepare"])
            self.assertIsNone(plan_next["pending_release_tag"])
            self.assertEqual(plan_next["previous_tag"], tag)

    def test_an_ordinary_merge_still_prepares_a_release(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            _git(root, "checkout", "-b", "topic")
            (root / "fix.txt").write_text("fix\n", encoding="utf-8")
            _git(root, "add", "fix.txt")
            _git(root, "commit", "-m", "fix(core): handle empty table cells")
            _git(root, "checkout", "main")
            _git(root, "merge", "--no-ff", "-m", "Merge pull request #13 from bharathvbcr/topic", "topic")

            plan = release_prep.plan_release(root, bump="auto")
            self.assertTrue(plan["should_prepare"])
            self.assertIsNone(plan["pending_release_tag"])

    def test_verify_tag_target_refuses_a_merge_that_did_not_change_the_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            # The fixture's manifest names a tag that does not exist yet, exactly as main
            # does between releases: tagging here would publish whatever main holds.
            (root / "fix.txt").write_text("fix\n", encoding="utf-8")
            _git(root, "add", "fix.txt")
            _git(root, "commit", "-m", "fix(core): handle empty table cells")
            with self.assertRaisesRegex(release_prep.ReleasePrepError, "did not change"):
                release_prep.verify_tag_target(root)

    def test_release_notes_state_the_manifests_minimum_macos(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            manifest_path = root / "release-manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["minimum_macos"] = "14.2"
            manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
            release_metadata.sync_website_files(root)
            (root / "fix.txt").write_text("fix\n", encoding="utf-8")
            _git(root, "add", ".")
            _git(root, "commit", "-m", "fix(core): handle empty table cells")

            tag = release_prep.prepare_release(root, bump="auto")["tag"]

            notes = (root / f"docs/releases/{tag}.md").read_text(encoding="utf-8")
            self.assertIn("for **macOS 14.2 or later**", notes)
            self.assertIn("Intel Macs running macOS 14.2 or later", notes)
            readme = (root / "docs/releases/README.md").read_text(encoding="utf-8")
            row = next(line for line in readme.splitlines() if line.startswith(f"| [{tag}]({tag}.md) |"))
            self.assertIn("macOS 14.2+", row)
            for text in (notes, row):
                self.assertNotIn("macOS 26", text)

    def test_skips_when_head_is_release_sync_commit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            (root / "README.tmp").write_text("sync\n", encoding="utf-8")
            _git(root, "add", "README.tmp")
            _git(root, "commit", "-m", "chore(release): sync published metadata for v0.0.4")

            plan = release_prep.plan_release(root, bump="auto")
            self.assertFalse(plan["should_prepare"])


class ReleasePublishAndSyncTests(unittest.TestCase):
    def test_sync_published_updates_manifest_website_and_releases_readme(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            (root / "fix.txt").write_text("fix\n", encoding="utf-8")
            _git(root, "add", "fix.txt")
            _git(root, "commit", "-m", "fix(editor): stabilize caret scroll")
            release_prep.prepare_release(root, bump="patch")

            staged_dir = root / "dist/MarkDev-0.0.6-macos"
            staged_dir.mkdir(parents=True)
            staged_manifest = staged_dir / "MarkDev-0.0.6-macos.json"
            staged_manifest.write_text(
                json.dumps({
                    "tag": "v0.0.6",
                    "version": "0.0.6",
                    "build": "12",
                    "commit": "0" * 40,
                    "architectures": ["arm64", "x86_64"],
                    "minimum_macos": "26.0",
                    "distribution": {
                        "signature": "ad-hoc",
                        "hardened_runtime": False,
                        "notarized": False,
                    },
                    "archive": "MarkDev-0.0.6-macos.zip",
                    "sha256": "a" * 64,
                }),
                encoding="utf-8",
            )

            with chdir(root):
                updated = release.sync_published("v0.0.6", published_at="2026-12-13")

            self.assertEqual(updated["published"]["tag"], "v0.0.6")
            self.assertEqual(updated["published"]["architectures"], ["arm64", "x86_64"])
            manifest, website_data = release_metadata.validate_repository_consistency(root)
            self.assertEqual(manifest["published"]["tag"], "v0.0.6")
            self.assertEqual(website_data["published"]["architecture_label"], "Universal (Apple silicon and Intel)")

            index_html = (root / "website/index.html").read_text(encoding="utf-8")
            self.assertIn("Download v0.0.6", index_html)
            self.assertIn("<strong>v0.0.6, Universal (Apple silicon and Intel)</strong>", index_html)

            readme = (root / "docs/releases/README.md").read_text(encoding="utf-8")
            self.assertIn("| [v0.0.6](v0.0.6.md) | Latest published GitHub release |", readme)
            self.assertIn("| [v0.0.3](v0.0.3.md) | Published GitHub release |", readme)

    def test_publish_locked_verifies_draft_and_publishes_latest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            asset_dir = root / "dist/MarkDev-0.1.0-macos"
            asset_dir.mkdir(parents=True)
            paths = [
                asset_dir / "MarkDev-0.1.0-macos.zip",
                asset_dir / "MarkDev-0.1.0-macos.zip.sha256",
                asset_dir / "MarkDev-0.1.0-macos.json",
            ]
            for p in paths:
                p.write_bytes(b"payload")
            snapshot = release.asset_snapshot(paths)
            remote_assets = [
                {"name": name, "size": info["size"], "digest": info["digest"], "state": "uploaded"}
                for name, info in snapshot.items()
            ]
            commands = []

            def publish_with_latest(latest_tag):
                commands = []

                def fake_run(*args, **_kwargs):
                    commands.append(args)
                    if args[:2] == ("git", "ls-remote"):
                        return subprocess.CompletedProcess(args, 0, f"{'1' * 40}\trefs/tags/v0.1.0^{{}}\n", "")
                    if args[:3] == ("gh", "release", "edit"):
                        return subprocess.CompletedProcess(args, 0, "", "")
                    if args[:3] == ("gh", "release", "view"):
                        requested = args[args.index("--json") + 1].split(",")
                        unknown = sorted(set(requested) - GH_RELEASE_VIEW_JSON_FIELDS)
                        if unknown:
                            # What the pinned gh does with a field it does not have.
                            raise release.ReleaseError(f"gh failed (1): Unknown JSON field: {unknown[0]!r}")
                        view = {
                            "tagName": "v0.1.0",
                            "isDraft": False,
                            "url": "https://github.com/bharathvbcr/MarkDev/releases/tag/v0.1.0",
                            "publishedAt": "2026-12-13T18:00:00Z",
                        }
                        return subprocess.CompletedProcess(
                            args, 0, json.dumps({key: view[key] for key in requested}), "")
                    if args[:3] == ("gh", "api", "repos/{owner}/{repo}/releases/latest"):
                        return subprocess.CompletedProcess(args, 0, latest_tag + "\n", "")
                    raise AssertionError(f"unexpected command: {args}")

                with chdir(root), \
                    mock.patch.object(release, "_verify_assets_locked", return_value={"tag": "v0.1.0", "version": "0.1.0", "build": "12", "commit": "1" * 40}), \
                    mock.patch.object(release, "release_view", return_value={"tagName": "v0.1.0", "isDraft": True, "assets": remote_assets, "url": "https://example.com/draft"}), \
                    mock.patch.object(release, "run", side_effect=fake_run):
                    return release._publish_locked("v0.1.0"), commands

            published, commands = publish_with_latest("v0.1.0")
            self.assertFalse(published["isDraft"])
            self.assertIn(("gh", "release", "edit", "v0.1.0", "--draft=false", "--latest"), commands)

            with self.assertRaisesRegex(release.ReleaseError, "Latest"):
                publish_with_latest("v0.0.9")


# The fields `gh release view --json` accepts in the pinned GitHub CLI
# (gh 2.95.0, `just verify-github-cli`). It has no `isLatest`.
GH_RELEASE_VIEW_JSON_FIELDS = frozenset({
    "apiUrl", "assets", "author", "body", "createdAt", "databaseId", "id",
    "isDraft", "isImmutable", "isPrerelease", "name", "publishedAt", "tagName",
    "tarballUrl", "targetCommitish", "uploadUrl", "url", "zipballUrl",
})


def _write_notarized_assets(root, tag, cask_digest=None):
    stem = release.asset_stem(tag)
    directory = Path(root) / "dist-notarized"
    directory.mkdir(parents=True)
    dmg = directory / f"{stem}.dmg"
    dmg.write_bytes(b"notarized-dmg-payload")
    sha = hashlib.sha256(dmg.read_bytes()).hexdigest()
    (directory / f"{stem}.dmg.sha256").write_text(f"{sha}  {dmg.name}\n", encoding="utf-8")
    (directory / "markdev.rb").write_text(f'cask "markdev" do\n  sha256 "{cask_digest or sha}"\nend\n', encoding="utf-8")
    return directory


class NotarizedAssetTests(unittest.TestCase):
    def test_no_notarized_directory_means_no_notarized_assets(self):
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            self.assertEqual(release.notarized_asset_paths("v0.1.0"), [])

    def test_notarized_assets_are_exact_and_agree_with_the_dmg(self):
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            _write_notarized_assets(tmp, "v0.1.0")
            names = [path.name for path in release.notarized_asset_paths("v0.1.0")]
            self.assertEqual(names, ["MarkDev-0.1.0-macos.dmg", "MarkDev-0.1.0-macos.dmg.sha256", "markdev.rb"])

            (Path(tmp) / "dist-notarized/appcast.xml").write_text("<rss/>", encoding="utf-8")
            with self.assertRaisesRegex(release.ReleaseError, "exactly"):
                release.notarized_asset_paths("v0.1.0")

        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            _write_notarized_assets(tmp, "v0.1.0", cask_digest="0" * 64)
            with self.assertRaisesRegex(release.ReleaseError, "cask"):
                release.notarized_asset_paths("v0.1.0")

        with tempfile.TemporaryDirectory() as tmp, chdir(tmp):
            directory = _write_notarized_assets(tmp, "v0.1.0")
            (directory / "MarkDev-0.1.0-macos.dmg.sha256").write_text(f"{'0' * 64}  MarkDev-0.1.0-macos.dmg\n", encoding="utf-8")
            with self.assertRaisesRegex(release.ReleaseError, "checksum"):
                release.notarized_asset_paths("v0.1.0")

    def test_publish_refuses_a_release_missing_its_notarized_assets(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            asset_dir = root / "dist/MarkDev-0.1.0-macos"
            asset_dir.mkdir(parents=True)
            staged = [asset_dir / f"MarkDev-0.1.0-macos{suffix}" for suffix in release.ASSET_SUFFIXES]
            for path in staged:
                path.write_bytes(b"payload")
            _write_notarized_assets(root, "v0.1.0")
            with chdir(root):
                notarized = release.notarized_asset_paths("v0.1.0")
                staged_only = release.asset_snapshot(staged)
                everything = release.asset_snapshot(staged + notarized)

            def remote(snapshot):
                return [
                    {"name": name, "size": info["size"], "digest": info["digest"], "state": "uploaded"}
                    for name, info in snapshot.items()
                ]

            def fake_run(*args, **_kwargs):
                if args[:2] == ("git", "ls-remote"):
                    return subprocess.CompletedProcess(args, 0, f"{'1' * 40}\trefs/tags/v0.1.0^{{}}\n", "")
                if args[:3] == ("gh", "release", "edit"):
                    return subprocess.CompletedProcess(args, 0, "", "")
                if args[:3] == ("gh", "release", "view"):
                    return subprocess.CompletedProcess(args, 0, json.dumps({"tagName": "v0.1.0", "isDraft": False, "url": "u"}), "")
                if args[:3] == ("gh", "api", "repos/{owner}/{repo}/releases/latest"):
                    return subprocess.CompletedProcess(args, 0, "v0.1.0\n", "")
                raise AssertionError(f"unexpected command: {args}")

            verified = {"tag": "v0.1.0", "version": "0.1.0", "build": "12", "commit": "1" * 40}
            for snapshot, should_publish in ((staged_only, False), (everything, True)):
                with self.subTest(remote=sorted(snapshot)), chdir(root), \
                    mock.patch.object(release, "_verify_assets_locked", return_value=verified), \
                    mock.patch.object(release, "release_view", return_value={"tagName": "v0.1.0", "isDraft": True, "assets": remote(snapshot), "url": "d"}), \
                    mock.patch.object(release, "run", side_effect=fake_run):
                    if should_publish:
                        self.assertFalse(release._publish_locked("v0.1.0")["isDraft"])
                    else:
                        with self.assertRaisesRegex(release.ReleaseError, "missing required assets"):
                            release._publish_locked("v0.1.0")

    def test_sync_published_records_the_notarized_dmg(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = _create_fixture_repo(Path(tmp))
            (root / "fix.txt").write_text("fix\n", encoding="utf-8")
            _git(root, "add", "fix.txt")
            _git(root, "commit", "-m", "fix(editor): stabilize caret scroll")
            tag = release_prep.prepare_release(root, bump="patch")["tag"]
            version = tag[1:]
            staged_dir = root / f"dist/MarkDev-{version}-macos"
            staged_dir.mkdir(parents=True)
            (staged_dir / f"MarkDev-{version}-macos.json").write_text(
                json.dumps({
                    "tag": tag,
                    "version": version,
                    "build": "12",
                    "commit": "0" * 40,
                    "architectures": ["arm64", "x86_64"],
                    "minimum_macos": release.RELEASE_MINIMUM_MACOS,
                    "distribution": dict(release.AUTOMATED_DISTRIBUTION),
                    "archive": f"MarkDev-{version}-macos.zip",
                    "sha256": "a" * 64,
                }),
                encoding="utf-8",
            )
            _write_notarized_assets(root, tag)

            with chdir(root):
                updated = release.sync_published(tag, published_at="2026-12-13")

            published = updated["published"]
            self.assertEqual(published["archive"], f"MarkDev-{version}-macos.dmg")
            self.assertEqual(published["signature"], "developer-id")
            self.assertTrue(published["hardened_runtime"])
            self.assertTrue(published["notarized"])
            self.assertTrue(published["download_url"].endswith(f"/{tag}/MarkDev-{version}-macos.dmg"))
            release_metadata.validate_repository_consistency(root)
            index_html = (root / "website/index.html").read_text(encoding="utf-8")
            self.assertIn("It is Developer ID signed and notarized.", index_html)

    def test_manifest_admits_a_dmg_only_for_a_notarized_developer_id_release(self):
        manifest = json.loads((REPO / "release-manifest.json").read_text(encoding="utf-8"))
        version = manifest["published"]["version"]
        tag = manifest["published"]["tag"]
        manifest["published"].update({
            "archive": f"MarkDev-{version}-macos.dmg",
            "download_url": f"{release_metadata.RELEASES_BASE_URL}/download/{tag}/MarkDev-{version}-macos.dmg",
            "signature": "developer-id",
            "hardened_runtime": True,
            "notarized": True,
        })
        release_metadata.validate_release_manifest(manifest)
        manifest["published"].update({"signature": "ad-hoc", "hardened_runtime": False, "notarized": False})
        with self.assertRaisesRegex(release_metadata.MetadataError, "DMG"):
            release_metadata.validate_release_manifest(manifest)


class WorkflowAndDocsContractTests(unittest.TestCase):
    def test_release_workflows_isolate_write_permissions_and_app_tokens(self):
        release_yml = (REPO / ".github/workflows/release.yml").read_text(encoding="utf-8")
        prep_yml = (REPO / ".github/workflows/release-prep.yml").read_text(encoding="utf-8")
        website_yml = (REPO / ".github/workflows/website.yml").read_text(encoding="utf-8")

        for name, content in (
            ("release.yml", release_yml),
            ("release-prep.yml", prep_yml),
            ("website.yml", website_yml),
        ):
            with self.subTest(workflow=name):
                checkouts = content.count("uses: actions/checkout@")
                self.assertGreater(checkouts, 0)
                self.assertEqual(content.count("persist-credentials: false"), checkouts)

        stage_match = re.search(r"(?ms)^  stage:\n(?P<body>.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", release_yml)
        self.assertIsNotNone(stage_match)
        self.assertNotIn("contents: write", stage_match.group("body"))
        self.assertIn("actions/create-github-app-token@", prep_yml)
        self.assertIn("actions/create-github-app-token@", release_yml)
        self.assertIn("tools/release/release_metadata.py render-site", website_yml)

    def test_tag_release_fires_only_for_this_repositorys_release_next_branch(self):
        prep_yml = (REPO / ".github/workflows/release-prep.yml").read_text(encoding="utf-8")
        job = re.search(r"(?ms)^  tag-release:\n(?P<body>.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", prep_yml)
        self.assertIsNotNone(job)
        condition = re.search(r"(?ms)^    if: >-\n(?P<expr>(?:      [^\n]*\n)+)", job.group("body"))
        self.assertIsNotNone(condition, "tag-release must carry a folded if: condition")
        expr = " ".join(condition.group("expr").split())
        for clause in (
            "github.event_name == 'pull_request'",
            "github.event.pull_request.merged == true",
            "github.event.pull_request.head.ref == 'release/next'",
            "github.event.pull_request.head.repo.full_name == github.repository",
        ):
            self.assertIn(clause, expr)
        # Every clause must hold: a label or a fork's release/next branch is not a Release PR.
        self.assertNotIn("||", expr)
        self.assertNotIn("labels", expr)
        self.assertIn("release_prep.py verify-tag-target", job.group("body"))

    def test_notarized_assets_reach_publish_and_sync_website(self):
        release_yml = (REPO / ".github/workflows/release.yml").read_text(encoding="utf-8")

        def job(name):
            match = re.search(rf"(?ms)^  {re.escape(name)}:\n(?P<body>.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", release_yml)
            self.assertIsNotNone(match, name)
            return match.group("body")

        notarize = job("notarize")
        self.assertIn("name: notarized-assets-${{ github.ref_name }}", notarize)
        self.assertRegex(notarize, r"(?m)^          path: notarized-assets/$")
        for name in ("publish", "sync-website"):
            with self.subTest(job=name):
                body = job(name)
                self.assertIn("notarize", re.search(r"(?m)^    needs: (.*)$", body).group(1))
                self.assertIn("needs.notarize.result == 'success'", body)
                self.assertIn("name: notarized-assets-${{ github.ref_name }}", body)
                self.assertIn("path: dist-notarized", body)

    def test_no_references_to_the_unreleased_tag_in_release_docs(self):
        self.assertEqual(release_metadata.unreleased_tag_reference_errors(REPO), [])


if __name__ == "__main__":
    unittest.main()
