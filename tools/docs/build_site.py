#!/usr/bin/env python3
"""Generate domain-parameterized crawler files and synchronize canonical metadata for website/."""

from __future__ import annotations

import argparse
from html import escape as html_escape
from pathlib import Path
import re
import sys
from urllib.parse import urlsplit
from xml.sax.saxutils import escape as xml_escape

DEFAULT_ORIGIN = "https://markdev.vbcr.dev/"
ROOT = Path(__file__).resolve().parents[2]
DEFAULT_SITE_DIR = ROOT / "website"


def normalize_origin(raw: str) -> str:
    value = raw.strip()
    if not value:
        raise ValueError("origin must not be empty")
    if any(ch.isspace() for ch in value):
        raise ValueError(f"origin must not contain whitespace: {raw!r}")
    parts = urlsplit(value)
    if parts.scheme not in ("http", "https"):
        raise ValueError(f"origin must use http:// or https://: {raw!r}")
    if not parts.netloc or "@" in parts.netloc:
        raise ValueError(f"origin must have a valid host without userinfo: {raw!r}")
    if parts.query or parts.fragment:
        raise ValueError(f"origin must not include query or fragment: {raw!r}")
    path = parts.path or "/"
    if not path.endswith("/"):
        path += "/"
    return f"{parts.scheme}://{parts.netloc}{path}"


def write_atomically(path: Path, content: str) -> None:
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(content, encoding="utf-8")
    tmp.replace(path)


def sync_index_html(index_path: Path, origin: str) -> None:
    text = index_path.read_text(encoding="utf-8")
    escaped_origin = html_escape(origin, quote=True)
    og_url_tag = f'<meta property="og:url" content="{escaped_origin}">'
    canonical_tag = f'<link rel="canonical" href="{escaped_origin}">'

    og_url_re = re.compile(r'<meta\s+property="og:url"\s+content="[^"]*"\s*/?>')
    canonical_re = re.compile(r'<link\s+rel="canonical"\s+href="[^"]*"\s*/?>')

    if og_url_re.search(text):
        text = og_url_re.sub(og_url_tag, text, count=1)
    else:
        og_type_re = re.compile(r'([ \t]*<meta\s+property="og:type"\s+content="[^"]*"\s*/?>)')
        match = og_type_re.search(text)
        if not match:
            raise RuntimeError(f"{index_path}: could not locate og:type meta tag")
        indent = re.match(r"[ \t]*", match.group(1)).group(0)
        text = text[: match.end()] + f"\n{indent}{og_url_tag}" + text[match.end() :]

    if canonical_re.search(text):
        text = canonical_re.sub(canonical_tag, text, count=1)
    else:
        og_url_match = re.search(r"([ \t]*)" + re.escape(og_url_tag), text)
        if not og_url_match:
            raise RuntimeError(f"{index_path}: could not locate og:url meta tag")
        indent = og_url_match.group(1)
        text = text[: og_url_match.end()] + f"\n{indent}{canonical_tag}" + text[og_url_match.end() :]

    write_atomically(index_path, text)


def render_robots_txt(origin: str) -> str:
    return f"User-agent: *\nAllow: /\n\nSitemap: {origin}sitemap.xml\n"


def render_sitemap_xml(origin: str) -> str:
    loc = xml_escape(origin)
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
        "  <url>\n"
        f"    <loc>{loc}</loc>\n"
        "  </url>\n"
        "</urlset>\n"
    )


def render_llms_txt(origin: str) -> str:
    return (
        "# MarkDev\n\n"
        "> Native macOS Markdown workspace. Write with live preview, connect local notes, "
        "and keep your terminal beside your ideas.\n\n"
        "## Website\n\n"
        f"- [MarkDev Home]({origin}): Product overview, workspace illustration, features, and FAQ.\n\n"
        "## Documentation\n\n"
        "- [Documentation Index](https://github.com/bharathvbcr/MarkDev/blob/main/docs/README.md): "
        "All guides and technical references.\n"
        "- [User Guide](https://github.com/bharathvbcr/MarkDev/blob/main/docs/user-guide.md): "
        "Opening files, vaults, split panes, terminal, and optional writing assistance.\n"
        "- [Markdown Support](https://github.com/bharathvbcr/MarkDev/blob/main/docs/markdown-support.md): "
        "Supported CommonMark extensions, math, Mermaid diagrams, and compatibility limits.\n"
        "- [Vault and Graph](https://github.com/bharathvbcr/MarkDev/blob/main/docs/vault-and-graph.md): "
        "Wikilinks, backlinks, unlinked mentions, and filtered link graphs.\n"
        "- [Getting Started](https://github.com/bharathvbcr/MarkDev/blob/main/docs/getting-started.md): "
        "Toolchain, architecture, and building from source.\n"
        "- [Troubleshooting](https://github.com/bharathvbcr/MarkDev/blob/main/docs/troubleshooting.md): "
        "Quick Look checks, diagnostics, and support.\n"
    )


def build_site(site_dir: Path, origin: str) -> None:
    normalized = normalize_origin(origin)
    index_path = site_dir / "index.html"
    if not index_path.is_file():
        raise FileNotFoundError(f"missing {index_path}")
    sync_index_html(index_path, normalized)
    write_atomically(site_dir / "robots.txt", render_robots_txt(normalized))
    write_atomically(site_dir / "sitemap.xml", render_sitemap_xml(normalized))
    write_atomically(site_dir / "llms.txt", render_llms_txt(normalized))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Synchronize canonical metadata and generate crawler files for website/."
    )
    parser.add_argument(
        "--origin",
        default=DEFAULT_ORIGIN,
        help=f"Target deployment origin URL (default: {DEFAULT_ORIGIN})",
    )
    parser.add_argument(
        "--site-dir",
        type=Path,
        default=DEFAULT_SITE_DIR,
        help="Website directory containing index.html (default: website/)",
    )
    args = parser.parse_args(argv)
    try:
        normalized = normalize_origin(args.origin)
        build_site(args.site_dir, normalized)
    except Exception as exc:
        print(f"build_site: {exc}", file=sys.stderr)
        return 1
    print(f"Website metadata built for {normalized} in {args.site_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
