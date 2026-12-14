#!/usr/bin/env python3
"""Generate and validate Sparkle 2 appcast.xml feeds; Python stdlib only."""
import argparse
from email.utils import format_datetime
from datetime import datetime, timezone
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

try:
    from tools.release.release import (
        RELEASE_MINIMUM_MACOS,
        ReleaseError,
        asset_directory,
        asset_stem,
        metadata,
    )
except ImportError:
    from release import (
        RELEASE_MINIMUM_MACOS,
        ReleaseError,
        asset_directory,
        asset_stem,
        metadata,
    )

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"
DEFAULT_REPO = "bharathvbcr/MarkDev"


def render_appcast(
    version,
    build,
    dmg_url,
    dmg_length,
    ed_signature,
    release_notes_url,
    pub_date=None,
    minimum_system_version=RELEASE_MINIMUM_MACOS,
    channel_link="https://github.com/bharathvbcr/MarkDev/releases",
):
    if not dmg_url.startswith("https://"):
        raise ReleaseError(f"Sparkle enclosure URL must use HTTPS: {dmg_url!r}")
    if not release_notes_url.startswith("https://"):
        raise ReleaseError(f"Sparkle release notes URL must use HTTPS: {release_notes_url!r}")
    if not isinstance(dmg_length, int) or dmg_length <= 0:
        raise ReleaseError(f"Sparkle enclosure byte length must be positive: {dmg_length!r}")
    if not ed_signature or not ed_signature.strip():
        raise ReleaseError("Sparkle appcast requires a non-empty EdDSA signature")
    if not minimum_system_version:
        raise ReleaseError("Sparkle appcast requires sparkle:minimumSystemVersion")

    if pub_date is None:
        pub_date = format_datetime(datetime.now(timezone.utc), usegmt=True)

    ET.register_namespace("sparkle", SPARKLE_NS)
    ET.register_namespace("dc", DC_NS)

    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "MarkDev Releases"
    ET.SubElement(channel, "link").text = channel_link
    ET.SubElement(channel, "description").text = "Signed and notarized MarkDev releases for macOS."
    ET.SubElement(channel, "language").text = "en"

    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"MarkDev {version}"
    ET.SubElement(item, "pubDate").text = pub_date
    ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = str(build)
    ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = minimum_system_version
    ET.SubElement(item, f"{{{SPARKLE_NS}}}releaseNotesLink").text = release_notes_url
    ET.SubElement(
        item,
        "enclosure",
        {
            "url": dmg_url,
            "length": str(dmg_length),
            "type": "application/octet-stream",
            f"{{{SPARKLE_NS}}}edSignature": ed_signature.strip(),
        },
    )

    ET.indent(rss, space="  ")
    return '<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(rss, encoding="unicode") + "\n"


def validate_appcast(
    xml_text,
    expected_version=None,
    expected_build=None,
    expected_min_os=RELEASE_MINIMUM_MACOS,
):
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError as error:
        raise ReleaseError(f"invalid appcast XML: {error}") from error

    if root.tag != "rss":
        raise ReleaseError(f"expected <rss> root element, got <{root.tag}>")
    channel = root.find("channel")
    if channel is None:
        raise ReleaseError("appcast is missing <channel>")
    items = channel.findall("item")
    if not items:
        raise ReleaseError("appcast contains no release <item> entries")

    for item in items:
        version_el = item.find(f"{{{SPARKLE_NS}}}version")
        short_el = item.find(f"{{{SPARKLE_NS}}}shortVersionString")
        min_os_el = item.find(f"{{{SPARKLE_NS}}}minimumSystemVersion")
        enclosure = item.find("enclosure")
        if version_el is None or not (version_el.text or "").strip():
            raise ReleaseError("appcast item is missing sparkle:version")
        if short_el is None or not (short_el.text or "").strip():
            raise ReleaseError("appcast item is missing sparkle:shortVersionString")
        if min_os_el is None or (min_os_el.text or "").strip() != expected_min_os:
            got = None if min_os_el is None else min_os_el.text
            raise ReleaseError(
                f"appcast item minimumSystemVersion is {got!r}; expected {expected_min_os!r}"
            )
        if enclosure is None:
            raise ReleaseError("appcast item is missing <enclosure>")
        url = enclosure.attrib.get("url", "")
        if not url.startswith("https://"):
            raise ReleaseError(f"appcast enclosure URL must use HTTPS: {url!r}")
        length = enclosure.attrib.get("length", "")
        if not length.isdigit() or int(length) <= 0:
            raise ReleaseError(f"appcast enclosure length must be a positive integer: {length!r}")
        ed_sig = enclosure.attrib.get(f"{{{SPARKLE_NS}}}edSignature", "").strip()
        if not ed_sig:
            raise ReleaseError("appcast enclosure is missing sparkle:edSignature")
        if expected_version is not None and short_el.text.strip() != expected_version:
            raise ReleaseError(
                f"appcast shortVersionString {short_el.text!r} != expected {expected_version!r}"
            )
        if expected_build is not None and version_el.text.strip() != str(expected_build):
            raise ReleaseError(
                f"appcast version {version_el.text!r} != expected {expected_build!r}"
            )


def generate_appcast(
    tag,
    dmg_path=None,
    ed_signature=None,
    output_path=None,
    repo=DEFAULT_REPO,
    pub_date=None,
):
    info = metadata(tag)
    stem = asset_stem(tag)
    target_dmg = Path(dmg_path) if dmg_path else asset_directory(tag) / f"{stem}.dmg"
    if not target_dmg.is_file():
        raise ReleaseError(f"missing DMG for appcast generation: {target_dmg}")
    dmg_length = target_dmg.stat().st_size

    dmg_url = f"https://github.com/{repo}/releases/download/{tag}/{stem}.dmg"
    notes_url = f"https://github.com/{repo}/releases/tag/{tag}"
    xml_text = render_appcast(
        version=info["version"],
        build=info["build"],
        dmg_url=dmg_url,
        dmg_length=dmg_length,
        ed_signature=ed_signature or "",
        release_notes_url=notes_url,
        pub_date=pub_date,
        channel_link=f"https://github.com/{repo}/releases",
    )
    validate_appcast(
        xml_text,
        expected_version=info["version"],
        expected_build=info["build"],
    )

    destination = (
        Path(output_path) if output_path else asset_directory(tag) / "appcast.xml"
    )
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(xml_text, encoding="utf-8")
    return destination


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    gen = subparsers.add_parser("generate", help="Generate Sparkle 2 appcast.xml")
    gen.add_argument("tag")
    gen.add_argument("--dmg", dest="dmg_path", default=None)
    gen.add_argument("--signature", dest="ed_signature", required=True)
    gen.add_argument("--output", dest="output_path", default=None)
    gen.add_argument("--repo", default=DEFAULT_REPO)
    gen.add_argument("--pub-date", default=None)

    ver = subparsers.add_parser("verify", help="Verify an existing Sparkle 2 appcast.xml")
    ver.add_argument("appcast_path")
    ver.add_argument("--version", default=None)
    ver.add_argument("--build", default=None)

    args = parser.parse_args(argv)
    try:
        if args.command == "generate":
            path = generate_appcast(
                args.tag,
                dmg_path=args.dmg_path,
                ed_signature=args.ed_signature,
                output_path=args.output_path,
                repo=args.repo,
                pub_date=args.pub_date,
            )
            print(f"generated {path}")
        elif args.command == "verify":
            xml_text = Path(args.appcast_path).read_text(encoding="utf-8")
            validate_appcast(
                xml_text,
                expected_version=args.version,
                expected_build=args.build,
            )
            print(f"verified {args.appcast_path}")
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
