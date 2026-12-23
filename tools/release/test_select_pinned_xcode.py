"""Runs tools/ci/select-pinned-xcode.sh against fake Xcode bundles.

`sudo` and `xcodebuild` are stubs placed first on PATH, so nothing here can
gain privileges or change the Xcode selected on the machine running the tests.
"""

from pathlib import Path
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tools/ci/select-pinned-xcode.sh"
MAJOR = int(re.search(r"expected_xcode_major='(\d+)'", (ROOT / "justfile").read_text())[1])


class SelectPinnedXcodeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        # The script reports physical paths; the macOS temp directory is a symlink.
        root = Path(temporary.name).resolve()
        self.applications = root / "Applications"
        self.applications.mkdir()
        self.github_env = root / "github_env"
        self.sudo_log = root / "sudo.log"
        stubs = root / "stubs"
        stubs.mkdir()
        self._executable(stubs / "sudo", f"printf '%s\\n' \"$*\" >> '{self.sudo_log}'")
        self._executable(stubs / "xcodebuild", "echo 'stub xcodebuild'")
        self.path = f"{stubs}:/usr/bin:/bin"
        for tool in ("sudo", "xcodebuild"):
            self.assertEqual(shutil.which(tool, path=self.path), str(stubs / tool))

    def reset(self):
        """Forget earlier bundles and results, so one subtest cannot fail the next."""
        shutil.rmtree(self.applications)
        self.applications.mkdir()
        self.sudo_log.unlink(missing_ok=True)
        self.github_env.unlink(missing_ok=True)

    def _executable(self, path, body):
        path.write_text(f"#!/bin/sh\n{body}\n")
        path.chmod(0o755)

    def xcode(self, name, version, build=None, licence="GM", exit_code=0):
        """Create a fake bundle whose xcodebuild reports `version` and `build`."""
        application = self.applications / name
        binaries = application / "Contents/Developer/usr/bin"
        binaries.mkdir(parents=True)
        build = build or f"{version.split('.')[0]}A100"
        self._executable(
            binaries / "xcodebuild",
            f"echo 'Xcode {version}'; echo 'Build version {build}'; exit {exit_code}",
        )
        resources = application / "Contents/Resources"
        resources.mkdir()
        if licence is not None:
            with (resources / "LicenseInfo.plist").open("wb") as plist:
                plistlib.dump({"licenseID": "EA2002", "licenseType": licence}, plist)
        return application

    def alias(self, name, application):
        (self.applications / name).symlink_to(application)

    def run_script(self, *arguments, **environment):
        return subprocess.run(
            ["/bin/bash", str(SCRIPT), *(arguments or (str(self.applications),))],
            env={"PATH": self.path, "HOME": os.environ.get("HOME", "/"), **environment},
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def assert_selects(self, application):
        result = self.run_script(GITHUB_ENV=str(self.github_env))
        self.assertEqual(result.returncode, 0, result.stderr)
        developer = application / "Contents/Developer"
        self.assertEqual(self.sudo_log.read_text(), f"xcode-select --switch {developer}\n")
        self.assertEqual(self.github_env.read_text(), f"DEVELOPER_DIR={developer}\n")
        self.assertIn(f"Selected {application} ", result.stdout)
        return result

    def assert_selects_nothing(self, *messages):
        result = self.run_script(GITHUB_ENV=str(self.github_env))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertFalse(self.sudo_log.exists(), "a failed selection switched Xcode")
        self.assertFalse(self.github_env.exists(), "a failed selection exported DEVELOPER_DIR")
        self.assertIn("::error::", result.stderr)
        for message in messages:
            self.assertIn(message, result.stderr)

    def test_every_version_shape_is_accepted(self):
        for suffix in ("", ".0", ".1", ".0.1", ".08", ".08.09"):
            with self.subTest(version=f"{MAJOR}{suffix}"):
                self.reset()
                self.assert_selects(self.xcode("Xcode.app", f"{MAJOR}{suffix}"))

    def test_the_numerically_newest_version_wins_whatever_the_directory_order(self):
        # (older, newer); each pair is installed under names sorting both ways.
        pairs = (
            ("", ".1"),
            (".0", ".0.1"),
            (".0.1", ".1"),
            (".9", ".10"),
            (".1.9", ".1.10"),
            (".08", ".9"),
            (".07", ".08"),
        )
        for older, newer in pairs:
            for older_name, newer_name in (("Xcode_1.app", "Xcode_2.app"), ("Xcode_2.app", "Xcode_1.app")):
                with self.subTest(older=older, newer=newer, newer_name=newer_name):
                    self.reset()
                    self.xcode(older_name, f"{MAJOR}{older}")
                    self.assert_selects(self.xcode(newer_name, f"{MAJOR}{newer}"))

    def test_a_release_candidate_aliased_as_a_stable_version_is_passed_over(self):
        # The layout of GitHub's xcode-27 image 20261216.0451.1, whose release
        # candidate has the final build number, a GM licence, and plain symlinks.
        candidate = self.xcode(f"Xcode_{MAJOR}.3_Release_Candidate.app", f"{MAJOR}.3", f"{MAJOR}C47")
        self.alias(f"Xcode_{MAJOR}.3.0.app", candidate)
        self.alias(f"Xcode_{MAJOR}.3.app", candidate)
        stable = self.xcode(f"Xcode_{MAJOR}.2.app", f"{MAJOR}.2", f"{MAJOR}B52")
        self.alias(f"Xcode_{MAJOR}.2.0.app", stable)
        default = self.xcode(f"Xcode_{MAJOR}.1.app", f"{MAJOR}.1", f"{MAJOR}A9275")
        self.alias("Xcode.app", default)
        self.xcode(f"Xcode_{MAJOR}.app", f"{MAJOR}.0", f"{MAJOR}A266a")

        result = self.assert_selects(stable)
        self.assertEqual(result.stdout.count("is named as a prerelease"), 1, result.stdout)

    def test_other_prereleases_never_beat_a_stable_version(self):
        stable = self.xcode(f"Xcode_{MAJOR}.1.app", f"{MAJOR}.1")
        self.xcode("Xcode-beta.app", f"{MAJOR}.4")
        self.xcode(f"Xcode_{MAJOR}_beta_4.app", f"{MAJOR}.5")
        self.xcode(f"Xcode-{MAJOR}.6.0-Beta.2.app", f"{MAJOR}.6")
        self.xcode(f"Xcode_{MAJOR}.7.app", f"{MAJOR}.7", licence="Beta")
        self.assert_selects(stable)

    def test_a_prerelease_alone_is_refused_and_named(self):
        self.xcode(f"Xcode_{MAJOR}.3_Release_Candidate.app", f"{MAJOR}.3")
        self.assert_selects_nothing("Release_Candidate.app", "is named as a prerelease")

    def test_an_unreadable_licence_type_is_not_taken_for_a_stable_release(self):
        self.xcode("Xcode.app", f"{MAJOR}.1", licence=None)
        self.assert_selects_nothing("does not state its licence type")

    def test_other_major_versions_are_refused(self):
        self.xcode("Xcode_older.app", f"{MAJOR - 1}.6")
        self.xcode("Xcode_newer.app", f"{MAJOR + 1}.0")
        self.xcode("Xcode_longer.app", f"{MAJOR}0.1")
        self.assert_selects_nothing(f"Xcode {MAJOR - 1}.6", f"Xcode {MAJOR + 1}.0")

    def test_no_installed_xcode_is_reported(self):
        self.assert_selects_nothing(f"no Xcode in {self.applications}")

    def test_a_broken_xcodebuild_is_passed_over(self):
        self.xcode("Xcode_broken.app", f"{MAJOR}.9", exit_code=1)
        missing = self.xcode("Xcode_missing.app", f"{MAJOR}.8")
        (missing / "Contents/Developer/usr/bin/xcodebuild").unlink()
        working = self.xcode("Xcode.app", f"{MAJOR}.1")
        result = self.assert_selects(working)
        self.assertEqual(result.stdout.count("xcodebuild -version failed"), 2, result.stdout)

    def test_only_a_broken_xcodebuild_is_refused(self):
        self.xcode("Xcode.app", f"{MAJOR}.1", exit_code=1)
        self.assert_selects_nothing("xcodebuild -version failed")

    def test_outside_actions_the_choice_is_printed_rather_than_exported(self):
        application = self.xcode("Xcode.app", f"{MAJOR}.1")
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"export DEVELOPER_DIR='{application}/Contents/Developer'", result.stdout)

    def test_github_actions_cannot_redirect_the_search(self):
        self.xcode("Xcode.app", f"{MAJOR}.1")
        result = self.run_script(GITHUB_ACTIONS="true")
        self.assertEqual(result.returncode, 2)
        self.assertFalse(self.sudo_log.exists())

        calls = [
            (workflow.name, line.strip())
            for workflow in sorted((ROOT / ".github/workflows").glob("*.yml"))
            for line in workflow.read_text().splitlines()
            if "select-pinned-xcode" in line
        ]
        self.assertGreater(len(calls), 0)
        for workflow, line in calls:
            with self.subTest(workflow=workflow):
                self.assertEqual(line, "run: bash tools/ci/select-pinned-xcode.sh")

    def test_just_builds_with_an_exported_developer_dir(self):
        self.assertIn(
            'export DEVELOPER_DIR := env_var_or_default("DEVELOPER_DIR", '
            '"/Applications/Xcode.app/Contents/Developer")',
            (ROOT / "justfile").read_text(),
            "just must prefer the DEVELOPER_DIR that select-pinned-xcode.sh exports",
        )


if __name__ == "__main__":
    unittest.main()
