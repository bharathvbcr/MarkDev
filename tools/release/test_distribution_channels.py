"""Unit tests for notarized distribution channels, Homebrew Cask, Sparkle appcast, and markdev CLI."""
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest import mock

from tools.release import appcast, homebrew_cask, notarize, release

REPO = Path(__file__).resolve().parents[2]
CLI_SCRIPT = REPO / "app/MarkDev/CLI/markdev"


class HomebrewCaskTests(unittest.TestCase):
    def test_render_and_validate_cask_targets_sequoia_and_cli_binary(self):
        sha = "a" * 64
        rendered = homebrew_cask.render_cask("0.2.0", sha)
        homebrew_cask.validate_cask(rendered, "0.2.0", sha)
        self.assertIn('depends_on macos: ">= :sequoia"', rendered)
        self.assertIn('binary "#{appdir}/MarkDev.app/Contents/Resources/markdev"', rendered)
        self.assertIn("MarkDev-#{version}-macos.dmg", rendered)
        self.assertIn("auto_updates true", rendered)

    def test_render_cask_rejects_invalid_version_or_digest(self):
        with self.assertRaises(release.ReleaseError):
            homebrew_cask.render_cask("v0.2.0", "a" * 64)
        with self.assertRaises(release.ReleaseError):
            homebrew_cask.render_cask("0.2.0", "not-a-sha")

    def test_validate_cask_rejects_http_urls(self):
        sha = "b" * 64
        rendered = homebrew_cask.render_cask("0.2.0", sha).replace("https://", "http://")
        with self.assertRaises(release.ReleaseError):
            homebrew_cask.validate_cask(rendered, "0.2.0", sha)


class SparkleAppcastTests(unittest.TestCase):
    def test_render_and_validate_appcast_sets_macos_15_floor(self):
        xml_text = appcast.render_appcast(
            version="0.2.0",
            build="12",
            dmg_url="https://github.com/bharathvbcr/MarkDev/releases/download/v0.2.0/MarkDev-0.2.0-macos.dmg",
            dmg_length=42_000_000,
            ed_signature="BASE64EDDSASIGNATURE==",
            release_notes_url="https://github.com/bharathvbcr/MarkDev/releases/tag/v0.2.0",
            pub_date="Sun, 13 Dec 2026 18:00:00 GMT",
        )
        appcast.validate_appcast(
            xml_text,
            expected_version="0.2.0",
            expected_build="12",
            expected_min_os="15.0",
        )
        self.assertIn("<sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>", xml_text)
        self.assertIn('sparkle:edSignature="BASE64EDDSASIGNATURE=="', xml_text)

    def test_render_appcast_rejects_http_or_missing_signature(self):
        with self.assertRaises(release.ReleaseError):
            appcast.render_appcast(
                version="0.2.0",
                build="12",
                dmg_url="http://example.test/MarkDev.dmg",
                dmg_length=100,
                ed_signature="SIG",
                release_notes_url="https://example.test/notes",
            )
        with self.assertRaises(release.ReleaseError):
            appcast.render_appcast(
                version="0.2.0",
                build="12",
                dmg_url="https://example.test/MarkDev.dmg",
                dmg_length=100,
                ed_signature="",
                release_notes_url="https://example.test/notes",
            )

    def test_validate_appcast_rejects_wrong_minimum_os(self):
        xml_text = appcast.render_appcast(
            version="0.2.0",
            build="12",
            dmg_url="https://example.test/MarkDev.dmg",
            dmg_length=100,
            ed_signature="SIG",
            release_notes_url="https://example.test/notes",
            minimum_system_version="26.0",
        )
        with self.assertRaises(release.ReleaseError):
            appcast.validate_appcast(xml_text, expected_min_os="15.0")


class NotarizeToolingTests(unittest.TestCase):
    def test_notarize_artifact_invokes_notarytool_stapler_and_spctl_in_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dmg = root / "MarkDev-0.2.0-macos.dmg"
            dmg.write_bytes(b"fake-dmg-payload")
            key = root / "AuthKey_TEST1234.p8"
            key.write_text("-----BEGIN PRIVATE KEY-----\nfake\n-----END PRIVATE KEY-----\n")

            calls = []

            def fake_run(*args, **kwargs):
                calls.append(list(args))
                return subprocess.CompletedProcess(args, 0, "", "")

            with mock.patch.object(notarize, "run", side_effect=fake_run):
                notarize.notarize_artifact(
                    dmg,
                    key_path=key,
                    key_id="TEST1234",
                    issuer_id="00000000-0000-0000-0000-000000000000",
                )

            self.assertEqual(len(calls), 4)
            self.assertEqual(calls[0][:3], ["xcrun", "notarytool", "submit"])
            self.assertIn("--wait", calls[0])
            self.assertEqual(calls[1][:3], ["xcrun", "stapler", "staple"])
            self.assertEqual(calls[2][:3], ["xcrun", "stapler", "validate"])
            self.assertEqual(calls[3][:2], ["spctl", "--assess"])

    def test_release_verifies_weak_foundation_models_and_notarized_signatures(self):
        self.assertEqual(release.RELEASE_MINIMUM_MACOS, "15.0")

        weak_otool = subprocess.CompletedProcess(
            ["otool", "-L"],
            0,
            "\t/System/Library/Frameworks/FoundationModels.framework/Versions/A/FoundationModels (compatibility version 1.0.0, current version 1.0.0, weak)\n",
            "",
        )
        with mock.patch.object(release, "run", return_value=weak_otool):
            release.verify_framework_link_surface(Path("MarkDevKit"))

        strong_otool = subprocess.CompletedProcess(
            ["otool", "-L"],
            0,
            "\t/System/Library/Frameworks/FoundationModels.framework/Versions/A/FoundationModels (compatibility version 1.0.0, current version 1.0.0)\n",
            "",
        )
        with mock.patch.object(release, "run", return_value=strong_otool):
            with self.assertRaises(release.ReleaseError):
                release.verify_framework_link_surface(Path("MarkDevKit"))

        with mock.patch.object(release, "run", return_value=strong_otool):
            with self.assertRaises(release.ReleaseError):
                release.verify_quicklook_link_surface(Path("MarkDevQuickLook"))

        valid_dev_id = subprocess.CompletedProcess(
            ["codesign"],
            0,
            "",
            "CodeDirectory v=20500 size=100 flags=0x10000(runtime) hashes=1+1\n"
            "Authority=Developer ID Application: MarkDev Inc. (TEAM123456)\n"
            "TeamIdentifier=TEAM123456\n",
        )
        with mock.patch.object(release, "run", return_value=valid_dev_id):
            release.verify_notarized_signature(Path("MarkDev.app"))

        adhoc_sig = subprocess.CompletedProcess(
            ["codesign"],
            0,
            "",
            "CodeDirectory v=20400 size=100 flags=0x2(adhoc) hashes=1+1\n"
            "Signature=adhoc\n"
            "TeamIdentifier=not set\n",
        )
        with mock.patch.object(release, "run", return_value=adhoc_sig):
            with self.assertRaises(release.ReleaseError):
                release.verify_notarized_signature(Path("MarkDev.app"))


class MarkDevCLITests(unittest.TestCase):
    def test_cli_help_version_and_symlink_launch(self):
        self.assertTrue(CLI_SCRIPT.is_file(), "markdev CLI launcher must exist")
        self.assertTrue(os.access(CLI_SCRIPT, os.X_OK), "markdev CLI launcher must be executable")

        help_result = subprocess.run(
            [str(CLI_SCRIPT), "--help"],
            text=True,
            capture_output=True,
            check=True,
        )
        self.assertIn("Usage: markdev", help_result.stdout)

        with tempfile.TemporaryDirectory() as tmp:
            # The launcher resolves its own location with `cd -P`, and macOS's
            # temporary directory sits behind the /var -> /private/var symlink.
            root = Path(tmp).resolve()
            app = root / "MarkDev.app"
            resources = app / "Contents/Resources"
            resources.mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(
                plistlib.dumps(
                    {
                        "CFBundleShortVersionString": "0.2.0",
                        "CFBundleVersion": "12",
                    }
                )
            )
            bundled_cli = resources / "markdev"
            bundled_cli.write_text(CLI_SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
            bundled_cli.chmod(0o755)

            bin_dir = root / "bin"
            bin_dir.mkdir()
            symlinked_cli = bin_dir / "markdev"
            symlinked_cli.symlink_to(bundled_cli)

            log_file = root / "open_args.txt"
            fake_open = bin_dir / "open"
            fake_open.write_text(
                f'#!/usr/bin/env bash\nprintf "%s\\n" "$@" > "{log_file}"\n',
                encoding="utf-8",
            )
            fake_open.chmod(0o755)

            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"}
            version_out = subprocess.run(
                [str(symlinked_cli), "--version"],
                cwd=root,
                env=env,
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertEqual(version_out.stdout.strip(), "MarkDev 0.2.0 (12)")

            launch = subprocess.run(
                [str(symlinked_cli), "--new-window", "--wait", "README.md"],
                cwd=root,
                env=env,
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertEqual(launch.returncode, 0)
            recorded = log_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual(recorded, ["-n", "-W", "-a", str(app), str(root / "README.md")])


if __name__ == "__main__":
    unittest.main()
