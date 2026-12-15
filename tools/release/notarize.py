#!/usr/bin/env python3
"""Developer ID DMG packaging, Apple notarization, stapling, and Gatekeeper checks.

Python standard library only. Signing credentials and App Store Connect API keys
are supplied exclusively via protected CI environment variables or explicit CLI
paths and are never written into git-tracked files.
"""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

try:
    from tools.release.release import (
        RELEASE_DERIVED_DATA,
        ReleaseError,
        asset_directory,
        asset_stem,
        metadata,
        run,
        verify_bundle,
        verify_notarized_signature,
    )
except ImportError:
    from release import (
        RELEASE_DERIVED_DATA,
        ReleaseError,
        asset_directory,
        asset_stem,
        metadata,
        run,
        verify_bundle,
        verify_notarized_signature,
    )


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        while True:
            chunk = stream.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def dmg_path_for_tag(tag, output_dir=None):
    stem = asset_stem(tag)
    root = asset_directory(tag) if output_dir is None else Path(output_dir)
    return root / f"{stem}.dmg"


def build_dmg_command(staging_dir, volume_name, output_dmg):
    return [
        "hdiutil",
        "create",
        "-volname",
        volume_name,
        "-srcfolder",
        str(staging_dir),
        "-ov",
        "-format",
        "UDZO",
        "-imagekey",
        "zlib-level=9",
        str(output_dmg),
    ]


def build_codesign_dmg_command(identity, dmg_path):
    return [
        "codesign",
        "--force",
        "--timestamp",
        "--sign",
        identity,
        str(dmg_path),
    ]


def build_notary_submit_command(artifact_path, key_path, key_id, issuer_id):
    return [
        "xcrun",
        "notarytool",
        "submit",
        str(artifact_path),
        "--key",
        str(key_path),
        "--key-id",
        key_id,
        "--issuer",
        issuer_id,
        "--wait",
    ]


def build_staple_command(artifact_path):
    return ["xcrun", "stapler", "staple", "-v", str(artifact_path)]


def build_stapler_validate_command(artifact_path):
    return ["xcrun", "stapler", "validate", "-v", str(artifact_path)]


def build_gatekeeper_command(artifact_path, assess_type="open"):
    cmd = ["spctl", "--assess", "--type", assess_type, "--verbose=4"]
    if assess_type == "open":
        cmd.extend(["--context", "context:primary-signature"])
    cmd.append(str(artifact_path))
    return cmd


def package_dmg(tag, app_path=None, output_dir=None, identity=None, verify_app=True):
    info = metadata(tag)
    if app_path is None:
        app_path = Path(RELEASE_DERIVED_DATA) / "Build/Products/Release/MarkDev.app"
    else:
        app_path = Path(app_path)
    if not app_path.is_dir():
        raise ReleaseError(f"missing signed Release app bundle: {app_path}")

    if verify_app:
        expected = {
            **info,
            "commit": run("git", "rev-parse", "HEAD").stdout.strip(),
        }
        verify_bundle(
            app_path, expected,
            signature_verifier=verify_notarized_signature, identity_signed=True,
        )

    output_dmg = dmg_path_for_tag(tag, output_dir=output_dir)
    output_dmg.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="markdev-dmg-") as temp_dir:
        staging = Path(temp_dir) / "staging"
        staging.mkdir()
        staged_app = staging / "MarkDev.app"
        run("ditto", str(app_path), str(staged_app))
        (staging / "Applications").symlink_to("/Applications")

        if output_dmg.exists():
            output_dmg.unlink()
        volume_name = f"MarkDev {info['version']}"
        run(*build_dmg_command(staging, volume_name, output_dmg), timeout=600)

    if identity:
        run(*build_codesign_dmg_command(identity, output_dmg), timeout=300)
        run("codesign", "--verify", "--verbose=4", str(output_dmg), timeout=120)

    digest = sha256_file(output_dmg)
    checksum_path = output_dmg.with_name(output_dmg.name + ".sha256")
    checksum_path.write_text(f"{digest}  {output_dmg.name}\n", encoding="utf-8")
    return output_dmg, checksum_path, digest


def notarize_artifact(
    artifact_path,
    key_path,
    key_id,
    issuer_id,
    assess_type="open",
):
    artifact_path = Path(artifact_path)
    key_path = Path(key_path)
    if not artifact_path.exists():
        raise ReleaseError(f"missing artifact to notarize: {artifact_path}")
    if not key_path.is_file():
        raise ReleaseError(f"missing App Store Connect API key: {key_path}")
    if not key_id or not issuer_id:
        raise ReleaseError("notarization requires both key_id and issuer_id")

    run(
        *build_notary_submit_command(artifact_path, key_path, key_id, issuer_id),
        timeout=1800,
    )
    run(*build_staple_command(artifact_path), timeout=300)
    run(*build_stapler_validate_command(artifact_path), timeout=120)
    run(*build_gatekeeper_command(artifact_path, assess_type=assess_type), timeout=120)
    return artifact_path


def _resolve_notary_env(args):
    key_path = args.key_path or os.environ.get("APPLE_NOTARY_KEY_PATH", "")
    key_id = args.key_id or os.environ.get("APPLE_NOTARY_KEY_ID", "")
    issuer_id = args.issuer_id or os.environ.get("APPLE_NOTARY_ISSUER_ID", "")
    if not key_path or not key_id or not issuer_id:
        raise ReleaseError(
            "notarization requires APPLE_NOTARY_KEY_PATH, APPLE_NOTARY_KEY_ID, and APPLE_NOTARY_ISSUER_ID"
        )
    return key_path, key_id, issuer_id


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    dmg_parser = subparsers.add_parser("package-dmg", help="Create and sign a universal DMG")
    dmg_parser.add_argument("tag")
    dmg_parser.add_argument("--app", dest="app_path", default=None)
    dmg_parser.add_argument("--output-dir", default=None)
    dmg_parser.add_argument("--identity", default=os.environ.get("APPLE_SIGNING_IDENTITY", ""))
    dmg_parser.add_argument("--skip-app-verify", action="store_true")

    notarize_parser = subparsers.add_parser(
        "notarize", help="Submit DMG to Apple notary service, staple ticket, and verify Gatekeeper"
    )
    notarize_parser.add_argument("tag")
    notarize_parser.add_argument("--artifact", default=None)
    notarize_parser.add_argument("--output-dir", default=None)
    notarize_parser.add_argument("--key-path", default=None)
    notarize_parser.add_argument("--key-id", default=None)
    notarize_parser.add_argument("--issuer-id", default=None)
    notarize_parser.add_argument("--assess-type", choices=("open", "execute"), default="open")

    args = parser.parse_args(argv)
    try:
        if args.command == "package-dmg":
            dmg, checksum, digest = package_dmg(
                args.tag,
                app_path=args.app_path,
                output_dir=args.output_dir,
                identity=args.identity or None,
                verify_app=not args.skip_app_verify,
            )
            print(f"packaged {dmg} (sha256: {digest}, checksum: {checksum})")
        elif args.command == "notarize":
            key_path, key_id, issuer_id = _resolve_notary_env(args)
            artifact = (
                Path(args.artifact)
                if args.artifact
                else dmg_path_for_tag(args.tag, output_dir=args.output_dir)
            )
            notarize_artifact(
                artifact,
                key_path=key_path,
                key_id=key_id,
                issuer_id=issuer_id,
                assess_type=args.assess_type,
            )
            # Recompute checksum after stapling modifies the DMG container.
            digest = sha256_file(artifact)
            checksum_path = artifact.with_name(artifact.name + ".sha256")
            checksum_path.write_text(f"{digest}  {artifact.name}\n", encoding="utf-8")
            print(f"notarized and stapled {artifact} (sha256: {digest})")
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
