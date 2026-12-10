"""Synthetic check verifying markdev.vbcr.dev serves MarkDev rather than bharath.vbcr.dev."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from html.parser import HTMLParser
import sys
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
import xml.etree.ElementTree as ET

DEFAULT_BASE_URL = "https://markdev.vbcr.dev"
EXPECTED_CANONICAL = "https://markdev.vbcr.dev/"
FORBIDDEN_HOST = "bharath.vbcr.dev"
NOT_FOUND_PATHS = ("/markdev", "/waylode")
USER_AGENT = "MarkDev-Site-Monitor/1.0"


@dataclass(frozen=True)
class HttpResponse:
    status: int
    body: str


class HeadParser(HTMLParser):
    def __init__(self, body: str):
        super().__init__(convert_charrefs=True)
        self.title_parts: list[str] = []
        self._in_title = False
        self.canonical_urls: list[str] = []
        self.og_urls: list[str] = []
        self.feed(body)
        self.close()

    @property
    def title(self) -> str:
        return "".join(self.title_parts).strip()

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attr_map = dict(attrs)
        if tag == "title":
            self._in_title = True
        elif tag == "link" and attr_map.get("rel") == "canonical" and attr_map.get("href"):
            self.canonical_urls.append(attr_map["href"])
        elif tag == "meta" and attr_map.get("property") == "og:url" and attr_map.get("content"):
            self.og_urls.append(attr_map["content"])

    def handle_endtag(self, tag: str) -> None:
        if tag == "title":
            self._in_title = False

    def handle_data(self, data: str) -> None:
        if self._in_title:
            self.title_parts.append(data)


def fetch_url(url: str, timeout: float = 15.0) -> HttpResponse:
    request = Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urlopen(request, timeout=timeout) as response:
            body = response.read().decode("utf-8", errors="replace")
            return HttpResponse(status=response.status, body=body)
    except HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        return HttpResponse(status=exc.code, body=body)


def verify_site(base_url: str, timeout: float = 15.0) -> list[str]:
    base = base_url.rstrip("/")
    errors: list[str] = []

    def safe_fetch(path: str) -> HttpResponse | None:
        url = f"{base}{path}"
        try:
            return fetch_url(url, timeout=timeout)
        except URLError as exc:
            errors.append(f"{path}: request failed ({exc})")
            return None

    # 1. Homepage
    home = safe_fetch("/")
    if home is not None:
        if home.status != 200:
            errors.append(f"/: expected HTTP 200, got {home.status}")
        head = HeadParser(home.body)
        if "MarkDev" not in head.title:
            errors.append(f"/: expected MarkDev title, got {head.title!r}")
        if FORBIDDEN_HOST in home.body.lower():
            errors.append(f"/: response contains forbidden host {FORBIDDEN_HOST}")
        if EXPECTED_CANONICAL not in head.canonical_urls:
            errors.append(
                f"/: expected canonical {EXPECTED_CANONICAL!r}, got {head.canonical_urls!r}"
            )
        if EXPECTED_CANONICAL not in head.og_urls:
            errors.append(
                f"/: expected og:url {EXPECTED_CANONICAL!r}, got {head.og_urls!r}"
            )

    # 2. robots.txt
    robots = safe_fetch("/robots.txt")
    if robots is not None:
        if robots.status != 200:
            errors.append(f"/robots.txt: expected HTTP 200, got {robots.status}")
        expected_sitemap = f"Sitemap: {EXPECTED_CANONICAL}sitemap.xml"
        if expected_sitemap not in robots.body:
            errors.append(f"/robots.txt: missing {expected_sitemap!r}")
        if FORBIDDEN_HOST in robots.body.lower():
            errors.append(f"/robots.txt: contains forbidden host {FORBIDDEN_HOST}")

    # 3. sitemap.xml
    sitemap = safe_fetch("/sitemap.xml")
    if sitemap is not None:
        if sitemap.status != 200:
            errors.append(f"/sitemap.xml: expected HTTP 200, got {sitemap.status}")
        if FORBIDDEN_HOST in sitemap.body.lower():
            errors.append(f"/sitemap.xml: contains forbidden host {FORBIDDEN_HOST}")
        try:
            tree = ET.fromstring(sitemap.body)
        except ET.ParseError as exc:
            errors.append(f"/sitemap.xml: invalid XML ({exc})")
        else:
            locs = [
                (elem.text or "").strip()
                for elem in tree.iter()
                if elem.tag.endswith("loc")
            ]
            if EXPECTED_CANONICAL not in locs:
                errors.append(
                    f"/sitemap.xml: missing <loc>{EXPECTED_CANONICAL}</loc>"
                )

    # 4. llms.txt
    llms = safe_fetch("/llms.txt")
    if llms is not None:
        if llms.status != 200:
            errors.append(f"/llms.txt: expected HTTP 200, got {llms.status}")
        if "MarkDev" not in llms.body or EXPECTED_CANONICAL not in llms.body:
            errors.append(
                f"/llms.txt: must mention MarkDev and {EXPECTED_CANONICAL}"
            )
        if FORBIDDEN_HOST in llms.body.lower():
            errors.append(f"/llms.txt: contains forbidden host {FORBIDDEN_HOST}")

    # 5. Unmapped routes must return HTTP 404 with MarkDev 404.html (not SPA fallback)
    for path in NOT_FOUND_PATHS:
        resp = safe_fetch(path)
        if resp is None:
            continue
        if resp.status != 404:
            errors.append(f"{path}: expected HTTP 404, got {resp.status}")
        head = HeadParser(resp.body)
        if "MarkDev" not in head.title:
            errors.append(f"{path}: expected MarkDev 404 title, got {head.title!r}")
        if FORBIDDEN_HOST in resp.body.lower():
            errors.append(f"{path}: contains forbidden host {FORBIDDEN_HOST}")

    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify live markdev.vbcr.dev routing, metadata, and 404 behavior."
    )
    parser.add_argument(
        "--base-url",
        default=DEFAULT_BASE_URL,
        help=f"Base URL to check (default: {DEFAULT_BASE_URL})",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=15.0,
        help="Per-request timeout in seconds (default: 15)",
    )
    args = parser.parse_args(argv)

    errors = verify_site(args.base_url, timeout=args.timeout)
    if errors:
        print(f"Live site check failed for {args.base_url}:", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1

    print(
        f"Live site check passed for {args.base_url} "
        f"(/, /robots.txt, /sitemap.xml, /llms.txt, {', '.join(NOT_FOUND_PATHS)})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
