#!/usr/bin/env python3
"""Canonical release manifest schema, consistency validation, and static website renderer."""

import argparse
from datetime import date
import html
import json
from pathlib import Path
import re
import sys

SCHEMA_VERSION = 1
REPO_SLUG = "bharathvbcr/MarkDev"
RELEASES_BASE_URL = f"https://github.com/{REPO_SLUG}/releases"
SEMVER_RE = re.compile(r"^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$")
TAG_RE = re.compile(r"^v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$")
ISO_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
MACOS_VERSION_RE = re.compile(r"^[1-9][0-9]*\.[0-9]+$")
VALID_ARCHITECTURES = ("arm64", "x86_64")
WORKSPACE_CRATE_NAMES = (
    "markdev",
    "markdev-corpus",
    "markdev-highlight",
    "markdev-html",
    "markdev-md",
    "markdev-sync",
    "markdev-vault",
)

FAQ_MACS_START = "<!-- release-metadata:faq-macs:start -->"
FAQ_MACS_END = "<!-- release-metadata:faq-macs:end -->"
DOWNLOAD_START = "<!-- release-metadata:download:start -->"
DOWNLOAD_END = "<!-- release-metadata:download:end -->"


class MetadataError(Exception):
    """Raised when release metadata is schema-invalid or inconsistent."""


def _is_positive_int(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 1


def _validate_architectures(architectures, label):
    if (
        not isinstance(architectures, list)
        or not architectures
        or any(arch not in VALID_ARCHITECTURES for arch in architectures)
        or len(set(architectures)) != len(architectures)
    ):
        raise MetadataError(
            f"{label}: architectures must be a non-empty unique subset of {list(VALID_ARCHITECTURES)}"
        )


def architecture_label(architectures):
    arch_set = set(architectures)
    if arch_set == {"arm64", "x86_64"}:
        return "Universal (Apple silicon and Intel)"
    if arch_set == {"arm64"}:
        return "Apple silicon only"
    if arch_set == {"x86_64"}:
        return "Intel only"
    raise MetadataError(f"unsupported architecture combination: {architectures!r}")


def format_display_date(iso_date):
    if not isinstance(iso_date, str) or ISO_DATE_RE.fullmatch(iso_date) is None:
        raise MetadataError(f"published_at must be YYYY-MM-DD, got {iso_date!r}")
    try:
        parsed = date.fromisoformat(iso_date)
    except ValueError as exc:
        raise MetadataError(f"invalid ISO date {iso_date!r}: {exc}") from exc
    return f"{parsed.strftime('%B')} {parsed.day}, {parsed.year}"


def load_json_file(path, label):
    path = Path(path)
    if not path.is_file():
        raise MetadataError(f"missing {label}: {path}")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise MetadataError(f"invalid JSON in {label} ({path}): {exc}") from exc
    if not isinstance(data, dict):
        raise MetadataError(f"{label} root must be a JSON object")
    return data


def validate_release_manifest(manifest):
    if not isinstance(manifest, dict):
        raise MetadataError("release-manifest.json root must be a JSON object")
    required_keys = {
        "schema_version",
        "version",
        "build",
        "tag",
        "minimum_macos",
        "architectures",
        "published",
    }
    missing = sorted(required_keys - set(manifest.keys()))
    if missing:
        raise MetadataError(f"release-manifest.json missing keys: {missing}")
    extra = sorted(set(manifest.keys()) - required_keys)
    if extra:
        raise MetadataError(f"release-manifest.json has unexpected keys: {extra}")

    if manifest["schema_version"] != SCHEMA_VERSION:
        raise MetadataError(
            f"release-manifest.json schema_version must be {SCHEMA_VERSION}, got {manifest['schema_version']!r}"
        )
    version = manifest["version"]
    if not isinstance(version, str) or SEMVER_RE.fullmatch(version) is None:
        raise MetadataError(f"release-manifest.json version must be MAJOR.MINOR.PATCH, got {version!r}")
    if not _is_positive_int(manifest["build"]):
        raise MetadataError(f"release-manifest.json build must be a positive integer, got {manifest['build']!r}")
    if manifest["tag"] != f"v{version}":
        raise MetadataError(
            f"release-manifest.json tag {manifest['tag']!r} does not match version {version!r}"
        )
    minimum_macos = manifest["minimum_macos"]
    if not isinstance(minimum_macos, str) or MACOS_VERSION_RE.fullmatch(minimum_macos) is None:
        raise MetadataError(f"release-manifest.json minimum_macos is invalid: {minimum_macos!r}")
    _validate_architectures(manifest["architectures"], "release-manifest.json")

    published = manifest["published"]
    if not isinstance(published, dict):
        raise MetadataError("release-manifest.json published must be a JSON object")
    pub_keys = {
        "version",
        "tag",
        "build",
        "published_at",
        "minimum_macos",
        "architectures",
        "signature",
        "hardened_runtime",
        "notarized",
        "release_url",
        "download_url",
        "archive",
    }
    pub_missing = sorted(pub_keys - set(published.keys()))
    if pub_missing:
        raise MetadataError(f"release-manifest.json published missing keys: {pub_missing}")
    pub_extra = sorted(set(published.keys()) - pub_keys)
    if pub_extra:
        raise MetadataError(f"release-manifest.json published has unexpected keys: {pub_extra}")

    pub_version = published["version"]
    if not isinstance(pub_version, str) or SEMVER_RE.fullmatch(pub_version) is None:
        raise MetadataError(f"published.version must be MAJOR.MINOR.PATCH, got {pub_version!r}")
    if published["tag"] != f"v{pub_version}":
        raise MetadataError(
            f"published.tag {published['tag']!r} does not match published.version {pub_version!r}"
        )
    if not _is_positive_int(published["build"]):
        raise MetadataError(f"published.build must be a positive integer, got {published['build']!r}")
    if published["build"] > manifest["build"]:
        raise MetadataError(
            f"published.build ({published['build']}) cannot exceed current build ({manifest['build']})"
        )
    format_display_date(published["published_at"])
    pub_min_macos = published["minimum_macos"]
    if not isinstance(pub_min_macos, str) or MACOS_VERSION_RE.fullmatch(pub_min_macos) is None:
        raise MetadataError(f"published.minimum_macos is invalid: {pub_min_macos!r}")
    _validate_architectures(published["architectures"], "release-manifest.json published")
    if published["signature"] not in ("ad-hoc", "developer-id"):
        raise MetadataError(f"published.signature must be 'ad-hoc' or 'developer-id', got {published['signature']!r}")
    if not isinstance(published["hardened_runtime"], bool):
        raise MetadataError("published.hardened_runtime must be a boolean")
    if not isinstance(published["notarized"], bool):
        raise MetadataError("published.notarized must be a boolean")

    zip_archive = f"MarkDev-{pub_version}-macos.zip"
    dmg_archive = f"MarkDev-{pub_version}-macos.dmg"
    if published["archive"] == dmg_archive:
        # Only the notarize job produces a DMG, and only with a Developer ID.
        if not (published["signature"] == "developer-id" and published["hardened_runtime"] and published["notarized"]):
            raise MetadataError(
                "published.archive may be a DMG only for a Developer ID signed, hardened, notarized release"
            )
        expected_archive = dmg_archive
    else:
        expected_archive = zip_archive
    if published["archive"] != expected_archive:
        raise MetadataError(
            f"published.archive must be {zip_archive!r} or a notarized {dmg_archive!r}, got {published['archive']!r}"
        )
    expected_release_url = f"{RELEASES_BASE_URL}/tag/{published['tag']}"
    if published["release_url"] != expected_release_url:
        raise MetadataError(
            f"published.release_url must be {expected_release_url!r}, got {published['release_url']!r}"
        )
    expected_download_url = f"{RELEASES_BASE_URL}/download/{published['tag']}/{expected_archive}"
    if published["download_url"] != expected_download_url:
        raise MetadataError(
            f"published.download_url must be {expected_download_url!r}, got {published['download_url']!r}"
        )
    return manifest


def build_website_release_metadata(manifest):
    validate_release_manifest(manifest)
    published = manifest["published"]
    return {
        "schema_version": SCHEMA_VERSION,
        "published": {
            "version": published["version"],
            "tag": published["tag"],
            "build": published["build"],
            "published_at": published["published_at"],
            "minimum_macos": published["minimum_macos"],
            "architectures": list(published["architectures"]),
            "architecture_label": architecture_label(published["architectures"]),
            "signature": published["signature"],
            "hardened_runtime": published["hardened_runtime"],
            "notarized": published["notarized"],
            "release_url": published["release_url"],
            "download_url": published["download_url"],
            "archive": published["archive"],
        },
        "source": {
            "version": manifest["version"],
            "tag": manifest["tag"],
            "build": manifest["build"],
            "minimum_macos": manifest["minimum_macos"],
            "architectures": list(manifest["architectures"]),
            "architecture_label": architecture_label(manifest["architectures"]),
        },
    }


def validate_website_release_metadata(data, manifest=None):
    if not isinstance(data, dict):
        raise MetadataError("website/release.json root must be a JSON object")
    expected_keys = {"schema_version", "published", "source"}
    if set(data.keys()) != expected_keys:
        raise MetadataError(
            f"website/release.json must have exact keys {sorted(expected_keys)}, got {sorted(data.keys())}"
        )
    if data["schema_version"] != SCHEMA_VERSION:
        raise MetadataError(
            f"website/release.json schema_version must be {SCHEMA_VERSION}, got {data['schema_version']!r}"
        )
    if manifest is not None:
        expected = build_website_release_metadata(manifest)
        if data != expected:
            raise MetadataError(
                "website/release.json does not match release-manifest.json; "
                "run `python3 tools/release/release_metadata.py sync-website`"
            )
    else:
        pub = data["published"]
        src = data["source"]
        if not isinstance(pub, dict) or not isinstance(src, dict):
            raise MetadataError("website/release.json published and source must be JSON objects")
        reconstructed = {
            "schema_version": data["schema_version"],
            "version": src.get("version"),
            "build": src.get("build"),
            "tag": src.get("tag"),
            "minimum_macos": src.get("minimum_macos"),
            "architectures": src.get("architectures"),
            "published": {k: v for k, v in pub.items() if k != "architecture_label"},
        }
        expected = build_website_release_metadata(reconstructed)
        if data != expected:
            raise MetadataError("website/release.json failed schema validation")
    return data


def read_project_yml_version(root=Path(".")):
    source = (Path(root) / "project.yml").read_text(encoding="utf-8")
    values = {}
    for key in ("MARKETING_VERSION", "CURRENT_PROJECT_VERSION"):
        matches = re.findall(rf'^\s*{key}:\s*"([^"\n]+)"\s*(?:#.*)?$', source, re.MULTILINE)
        if len(matches) != 1:
            raise MetadataError(f"expected exactly one quoted {key} in project.yml")
        values[key] = matches[0]
    if not re.fullmatch(r"[1-9][0-9]*", values["CURRENT_PROJECT_VERSION"]):
        raise MetadataError("CURRENT_PROJECT_VERSION in project.yml must be a positive integer")
    return values["MARKETING_VERSION"], int(values["CURRENT_PROJECT_VERSION"])


def read_cargo_toml_version(root=Path(".")):
    source = (Path(root) / "core/Cargo.toml").read_text(encoding="utf-8")
    match = re.search(
        r"(?ms)^\[workspace\.package\]\s*\n(?P<body>.*?)(?=^\[|\Z)",
        source,
    )
    if match is None:
        raise MetadataError("missing [workspace.package] section in core/Cargo.toml")
    versions = re.findall(r'^\s*version\s*=\s*"([^"\n]+)"\s*(?:#.*)?$', match.group("body"), re.MULTILINE)
    if len(versions) != 1:
        raise MetadataError("expected exactly one version in [workspace.package] of core/Cargo.toml")
    return versions[0]


def read_cargo_lock_workspace_versions(root=Path(".")):
    source = (Path(root) / "core/Cargo.lock").read_text(encoding="utf-8")
    found = {}
    for block in re.split(r"(?m)^\[\[package\]\]\s*$", source)[1:]:
        name_match = re.search(r'(?m)^name\s*=\s*"([^"\n]+)"\s*$', block)
        ver_match = re.search(r'(?m)^version\s*=\s*"([^"\n]+)"\s*$', block)
        if name_match and ver_match and name_match.group(1) in WORKSPACE_CRATE_NAMES:
            found[name_match.group(1)] = ver_match.group(1)
    return found


def update_cargo_lock_workspace_versions(root, version):
    lock_path = Path(root) / "core/Cargo.lock"
    source = lock_path.read_text(encoding="utf-8")
    parts = re.split(r"(?m)(^\[\[package\]\]\s*$)", source)
    if len(parts) < 3:
        raise MetadataError("core/Cargo.lock has no [[package]] entries")
    updated = [parts[0]]
    seen = set()
    for index in range(1, len(parts), 2):
        header = parts[index]
        body = parts[index + 1]
        name_match = re.search(r'(?m)^name\s*=\s*"([^"\n]+)"\s*$', body)
        if name_match and name_match.group(1) in WORKSPACE_CRATE_NAMES:
            crate_name = name_match.group(1)
            body, count = re.subn(
                r'(?m)^(version\s*=\s*")[^"\n]+(")',
                rf'\g<1>{version}\g<2>',
                body,
                count=1,
            )
            if count != 1:
                raise MetadataError(f"could not update version for {crate_name} in core/Cargo.lock")
            seen.add(crate_name)
        updated.append(header)
        updated.append(body)
    missing = sorted(set(WORKSPACE_CRATE_NAMES) - seen)
    if missing:
        raise MetadataError(f"core/Cargo.lock missing workspace packages: {missing}")
    lock_path.write_text("".join(updated), encoding="utf-8")


def validate_repository_consistency(root=Path(".")):
    root = Path(root)
    manifest = validate_release_manifest(load_json_file(root / "release-manifest.json", "release-manifest.json"))
    website_data = validate_website_release_metadata(
        load_json_file(root / "website/release.json", "website/release.json"),
        manifest=manifest,
    )

    project_version, project_build = read_project_yml_version(root)
    if project_version != manifest["version"]:
        raise MetadataError(
            f"project.yml MARKETING_VERSION ({project_version!r}) != release-manifest.json version ({manifest['version']!r})"
        )
    if project_build != manifest["build"]:
        raise MetadataError(
            f"project.yml CURRENT_PROJECT_VERSION ({project_build}) != release-manifest.json build ({manifest['build']})"
        )

    cargo_version = read_cargo_toml_version(root)
    if cargo_version != manifest["version"]:
        raise MetadataError(
            f"core/Cargo.toml [workspace.package] version ({cargo_version!r}) != release-manifest.json version ({manifest['version']!r})"
        )

    lock_versions = read_cargo_lock_workspace_versions(root)
    missing_crates = sorted(set(WORKSPACE_CRATE_NAMES) - set(lock_versions.keys()))
    if missing_crates:
        raise MetadataError(f"core/Cargo.lock missing workspace crates: {missing_crates}")
    for crate_name, crate_version in sorted(lock_versions.items()):
        if crate_version != manifest["version"]:
            raise MetadataError(
                f"core/Cargo.lock crate {crate_name} version ({crate_version!r}) != release-manifest.json version ({manifest['version']!r})"
            )

    return manifest, website_data


UNRELEASED_TAG_CLAIM_TEMPLATE = r"\b(?:past|after)\s+tag\s+`?{tag}`?"


def unreleased_tag_reference_errors(root=Path(".")):
    """Release docs that describe the manifest's not-yet-published tag as an existing Git tag.

    The unreleased tag is read from release-manifest.json rather than named here, so the
    check keeps meaning the same thing after every Release PR moves the version on.
    """
    root = Path(root)
    manifest = validate_release_manifest(load_json_file(root / "release-manifest.json", "release-manifest.json"))
    tag = manifest["tag"]
    if tag == manifest["published"]["tag"]:
        return []
    claim = re.compile(UNRELEASED_TAG_CLAIM_TEMPLATE.format(tag=re.escape(tag)), re.IGNORECASE)
    errors = []
    for doc_path in sorted((root / "docs/releases").glob("*.md")):
        if claim.search(doc_path.read_text(encoding="utf-8")):
            errors.append(f"{doc_path.relative_to(root).as_posix()}: references nonexistent Git tag {tag}")
    return errors


def _signing_sentence(published):
    if published["signature"] == "ad-hoc" and not published["notarized"]:
        return "It is ad-hoc signed and not notarized."
    if published["notarized"]:
        return "It is Developer ID signed and notarized."
    return f"It is signed ({published['signature']}) and not notarized."


def render_faq_macs_snippet(website_data):
    pub = website_data["published"]
    src = website_data["source"]
    min_macos = html.escape(pub["minimum_macos"].removesuffix(".0"))
    pub_tag = html.escape(pub["tag"])
    pub_arch = html.escape(pub["architecture_label"].replace("Universal", "universal"))
    if pub["version"] == src["version"]:
        sentence = (
            f"The app requires macOS {min_macos} or later. "
            f"The latest published {pub_tag} archive is {pub_arch}. "
            f'Read the <a href="#get">download notes below</a> before installing.'
        )
    else:
        sentence = (
            f"The app requires macOS {min_macos} or later. "
            f"CPU support depends on the artifact: the published {pub_tag} archive is {pub_arch}, "
            f"while current source has universal Release build settings. "
            f'Read the <a href="#get">download notes below</a> before choosing a build.'
        )
    return f"{FAQ_MACS_START}<p>{sentence}</p>{FAQ_MACS_END}"


def render_download_snippet(website_data):
    pub = website_data["published"]
    src = website_data["source"]
    min_macos = html.escape(pub["minimum_macos"].removesuffix(".0"))
    pub_tag = html.escape(pub["tag"])
    pub_date = html.escape(format_display_date(pub["published_at"]))
    pub_arch = html.escape(pub["architecture_label"])
    signing = html.escape(_signing_sentence(pub))
    release_url = html.escape(pub["release_url"], quote=True)

    if pub["version"] == src["version"]:
        cta_label = f"Download {pub_tag}"
        status_copy = (
            f"Latest published release ({pub_date}): "
            f"<strong>{pub_tag}, {pub_arch}</strong>. {signing}"
        )
    else:
        cta_label = f"Download {pub_tag}"
        src_tag = html.escape(src["tag"])
        status_copy = (
            f"Latest published release ({pub_date}): "
            f"<strong>{pub_tag}, {pub_arch}</strong>. {signing} "
            f"Current source is {src_tag} with universal Release build settings; "
            f"newer features may require a source build."
        )

    return (
        f"{DOWNLOAD_START}"
        f'<div class="actions">'
        f'<a class="button primary" href="{release_url}">{cta_label} <span aria-hidden="true">↗</span></a>'
        f'<a class="text-link" href="https://github.com/{REPO_SLUG}">Explore the source <span aria-hidden="true">↗</span></a>'
        f"</div>"
        f'<div class="release-note">'
        f'<p><strong>Before you download</strong> <span aria-hidden="true">·</span> macOS {min_macos} or later</p>'
        f"<p>{status_copy}</p>"
        f'<a href="https://github.com/{REPO_SLUG}/blob/main/docs/releases/README.md">'
        f'Read the version and signing notes <span aria-hidden="true">↗</span></a>'
        f"</div>"
        f"{DOWNLOAD_END}"
    )


def _replace_marker_block(text, start_marker, end_marker, replacement, label):
    pattern = re.compile(
        re.escape(start_marker) + r".*?" + re.escape(end_marker),
        re.DOTALL,
    )
    matches = pattern.findall(text)
    if len(matches) != 1:
        raise MetadataError(
            f"expected exactly one {label} marker block ({start_marker} .. {end_marker}), found {len(matches)}"
        )
    return pattern.sub(lambda _match: replacement, text, count=1)


def render_website_index(index_html, website_data):
    validate_website_release_metadata(website_data)
    rendered = _replace_marker_block(
        index_html,
        FAQ_MACS_START,
        FAQ_MACS_END,
        render_faq_macs_snippet(website_data),
        "faq-macs",
    )
    rendered = _replace_marker_block(
        rendered,
        DOWNLOAD_START,
        DOWNLOAD_END,
        render_download_snippet(website_data),
        "download",
    )
    return rendered


def sync_website_files(root=Path(".")):
    root = Path(root)
    manifest = validate_release_manifest(load_json_file(root / "release-manifest.json", "release-manifest.json"))
    website_data = build_website_release_metadata(manifest)
    website_json_path = root / "website/release.json"
    website_json_path.write_text(json.dumps(website_data, indent=2) + "\n", encoding="utf-8")
    index_path = root / "website/index.html"
    rendered = render_website_index(index_path.read_text(encoding="utf-8"), website_data)
    index_path.write_text(rendered, encoding="utf-8")
    return website_data


def render_site_from_json(root=Path(".")):
    root = Path(root)
    website_data = validate_website_release_metadata(
        load_json_file(root / "website/release.json", "website/release.json")
    )
    index_path = root / "website/index.html"
    rendered = render_website_index(index_path.read_text(encoding="utf-8"), website_data)
    index_path.write_text(rendered, encoding="utf-8")
    return website_data


def update_releases_readme_for_published(root, tag, build, architectures, minimum_macos, signature, notarized):
    readme_path = Path(root) / "docs/releases/README.md"
    lines = readme_path.read_text(encoding="utf-8").splitlines()
    arch_text = architecture_label(architectures)
    min_mac = minimum_macos.removesuffix(".0")
    sign_text = "ad-hoc signed and not notarized" if (signature == "ad-hoc" and not notarized) else signature
    notes_summary = f"{arch_text}, macOS {min_mac}+, {sign_text} (build {build})"

    updated_lines = []
    found_tag_row = False
    table_header_seen = False
    inserted = False

    for line in lines:
        if line.startswith("| --- |"):
            table_header_seen = True
            updated_lines.append(line)
            continue
        if line.startswith(f"| [{tag}]({tag}.md) |"):
            found_tag_row = True
            updated_lines.append(f"| [{tag}]({tag}.md) | Latest published GitHub release | {notes_summary} |")
            continue
        if "| Latest published GitHub release |" in line:
            line = line.replace("| Latest published GitHub release |", "| Published GitHub release |")
        updated_lines.append(line)

    if not found_tag_row and table_header_seen:
        rebuilt = []
        for line in updated_lines:
            rebuilt.append(line)
            if line.startswith("| --- |") and not inserted:
                rebuilt.append(f"| [{tag}]({tag}.md) | Latest published GitHub release | {notes_summary} |")
                inserted = True
        updated_lines = rebuilt

    readme_path.write_text("\n".join(updated_lines) + "\n", encoding="utf-8")


def sync_published_release(
    root,
    tag,
    build,
    published_at,
    architectures,
    minimum_macos,
    archive,
    signature="ad-hoc",
    hardened_runtime=False,
    notarized=False,
):
    root = Path(root)
    if TAG_RE.fullmatch(tag) is None:
        raise MetadataError(f"invalid release tag: {tag!r}")
    version = tag[1:]
    manifest_path = root / "release-manifest.json"
    manifest = validate_release_manifest(load_json_file(manifest_path, "release-manifest.json"))
    manifest["published"] = {
        "version": version,
        "tag": tag,
        "build": int(build),
        "published_at": published_at,
        "minimum_macos": minimum_macos,
        "architectures": list(architectures),
        "signature": signature,
        "hardened_runtime": bool(hardened_runtime),
        "notarized": bool(notarized),
        "release_url": f"{RELEASES_BASE_URL}/tag/{tag}",
        "download_url": f"{RELEASES_BASE_URL}/download/{tag}/{archive}",
        "archive": archive,
    }
    validate_release_manifest(manifest)
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    sync_website_files(root)
    update_releases_readme_for_published(
        root,
        tag=tag,
        build=int(build),
        architectures=architectures,
        minimum_macos=minimum_macos,
        signature=signature,
        notarized=notarized,
    )
    return manifest


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("validate", help="Validate release-manifest.json, project.yml, Cargo, and website/release.json")
    subparsers.add_parser("sync-website", help="Regenerate website/release.json and bake website/index.html from release-manifest.json")
    subparsers.add_parser("render-site", help="Bake website/index.html from website/release.json")

    args = parser.parse_args(argv)
    try:
        if args.command == "validate":
            manifest, _ = validate_repository_consistency(Path("."))
            print(f"release metadata valid: source={manifest['tag']} (build {manifest['build']}), published={manifest['published']['tag']}")
        elif args.command == "sync-website":
            data = sync_website_files(Path("."))
            print(f"synced website/release.json and website/index.html (published={data['published']['tag']}, source={data['source']['tag']})")
        elif args.command == "render-site":
            data = render_site_from_json(Path("."))
            print(f"rendered website/index.html from website/release.json (published={data['published']['tag']})")
    except MetadataError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
