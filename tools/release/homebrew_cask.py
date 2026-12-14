#!/usr/bin/env python3
"""Generate and validate the MarkDev Homebrew Cask formula; Python stdlib only."""
import argparse
import hashlib
from pathlib import Path
import re
import sys

try:
    from tools.release.release import ReleaseError, asset_directory, asset_stem, metadata
except ImportError:
    from release import ReleaseError, asset_directory, asset_stem, metadata

DEFAULT_REPO = "bharathvbcr/MarkDev"
DEFAULT_MINIMUM_MACOS = "sequoia"
_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
_SEMVER_RE = re.compile(r"^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$")


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        while True:
            chunk = stream.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def render_cask(
    version,
    sha256,
    repo=DEFAULT_REPO,
    minimum_macos=DEFAULT_MINIMUM_MACOS,
):
    if _SEMVER_RE.fullmatch(version or "") is None:
        raise ReleaseError(f"invalid Cask version: {version!r}")
    if _SHA256_RE.fullmatch(sha256 or "") is None:
        raise ReleaseError(f"invalid Cask SHA-256 digest: {sha256!r}")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo or ""):
        raise ReleaseError(f"invalid GitHub repository slug: {repo!r}")

    return f'''cask "markdev" do
  version "{version}"
  sha256 "{sha256}"

  url "https://github.com/{repo}/releases/download/v#{{version}}/MarkDev-#{{version}}-macos.dmg"
  name "MarkDev"
  desc "Native macOS Markdown workspace with Rust core and optional AI editing"
  homepage "https://github.com/{repo}"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: ">= :{minimum_macos}"

  app "MarkDev.app"
  binary "#{{appdir}}/MarkDev.app/Contents/Resources/markdev"

  zap trash: [
    "~/Library/Application Support/dev.markdev.MarkDev",
    "~/Library/Caches/dev.markdev.MarkDev",
    "~/Library/Preferences/dev.markdev.MarkDev.plist",
    "~/Library/Saved Application State/dev.markdev.MarkDev.savedState",
  ]
end
'''


def validate_cask(content, version, sha256, minimum_macos=DEFAULT_MINIMUM_MACOS):
    required_fragments = (
        'cask "markdev" do',
        f'version "{version}"',
        f'sha256 "{sha256}"',
        f'depends_on macos: ">= :{minimum_macos}"',
        'app "MarkDev.app"',
        'binary "#{appdir}/MarkDev.app/Contents/Resources/markdev"',
        "auto_updates true",
    )
    for fragment in required_fragments:
        if fragment not in content:
            raise ReleaseError(f"Homebrew Cask is missing required declaration: {fragment}")
    if "http://" in content:
        raise ReleaseError("Homebrew Cask must use HTTPS download URLs")


def generate_cask(tag, dmg_path=None, sha256=None, output_path=None, repo=DEFAULT_REPO):
    info = metadata(tag)
    stem = asset_stem(tag)
    if sha256 is None:
        target_dmg = Path(dmg_path) if dmg_path else asset_directory(tag) / f"{stem}.dmg"
        if not target_dmg.is_file():
            raise ReleaseError(f"missing DMG for Cask generation: {target_dmg}")
        sha256 = sha256_file(target_dmg)

    rendered = render_cask(info["version"], sha256, repo=repo)
    validate_cask(rendered, info["version"], sha256)

    destination = (
        Path(output_path) if output_path else asset_directory(tag) / "markdev.rb"
    )
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(rendered, encoding="utf-8")
    return destination, sha256


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    gen = subparsers.add_parser("generate", help="Generate markdev.rb Homebrew Cask")
    gen.add_argument("tag")
    gen.add_argument("--dmg", dest="dmg_path", default=None)
    gen.add_argument("--sha256", default=None)
    gen.add_argument("--output", dest="output_path", default=None)
    gen.add_argument("--repo", default=DEFAULT_REPO)

    ver = subparsers.add_parser("verify", help="Verify an existing markdev.rb Homebrew Cask")
    ver.add_argument("cask_path")
    ver.add_argument("tag")
    ver.add_argument("--sha256", required=True)

    args = parser.parse_args(argv)
    try:
        if args.command == "generate":
            path, digest = generate_cask(
                args.tag,
                dmg_path=args.dmg_path,
                sha256=args.sha256,
                output_path=args.output_path,
                repo=args.repo,
            )
            print(f"generated {path} (sha256: {digest})")
        elif args.command == "verify":
            info = metadata(args.tag)
            content = Path(args.cask_path).read_text(encoding="utf-8")
            validate_cask(content, info["version"], args.sha256)
            print(f"verified {args.cask_path}")
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
