"""Verify that the live MarkDev website serves expected content and routing."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import sys
import time
from typing import Mapping
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
import xml.etree.ElementTree as ET


DEFAULT_HOST = "markdev.vbcr.dev"
DEFAULT_HTTPS_ORIGIN = f"https://{DEFAULT_HOST}"
DEFAULT_HTTP_ORIGIN = f"http://{DEFAULT_HOST}"
DEFAULT_NOT_FOUND_PATH = "/markdev"
RELEASES_URL = "https://github.com/bharathvbcr/MarkDev/releases"
HOME_TITLE_MARKER = "<title>MarkDev"
NOT_FOUND_TITLE_MARKER = "<title>Page not found — MarkDev</title>"
USER_AGENT = "MarkDev-Site-Verifier/1.0"


@dataclass(frozen=True)
class HttpResponse:
    status: int
    headers: Mapping[str, str]
    body: str


class _NoRedirectHandler(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def fetch(url: str, timeout: float = 15.0) -> HttpResponse:
    """Perform a single HTTP GET without following redirects."""
    opener = build_opener(_NoRedirectHandler())
    request = Request(url, headers={"User-Agent": USER_AGENT}, method="GET")
    try:
        with opener.open(request, timeout=timeout) as response:
            body = response.read().decode("utf-8", errors="replace")
            headers = {k.lower(): v for k, v in response.headers.items()}
            return HttpResponse(status=response.status, headers=headers, body=body)
    except HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        headers = {k.lower(): v for k, v in exc.headers.items()}
        return HttpResponse(status=exc.code, headers=headers, body=body)


def _join_origin(origin: str, path: str) -> str:
    return f"{origin.rstrip('/')}/{path.lstrip('/')}"


def check_homepage(https_origin: str, expected_host: str, timeout: float, errors: list[str]) -> None:
    url = _join_origin(https_origin, "/")
    try:
        resp = fetch(url, timeout=timeout)
    except (URLError, TimeoutError, OSError) as exc:
        errors.append(f"homepage ({url}): request failed: {exc}")
        return

    if resp.status != 200:
        errors.append(f"homepage ({url}): expected HTTP 200, got {resp.status}")
        return

    if HOME_TITLE_MARKER not in resp.body:
        errors.append(
            f"homepage ({url}): missing MarkDev title marker {HOME_TITLE_MARKER!r} "
            "(domain may be serving an unrelated site)"
        )
    if RELEASES_URL not in resp.body:
        errors.append(f"homepage ({url}): missing GitHub Releases link {RELEASES_URL!r}")
    canonical_marker = f"https://{expected_host}/"
    if canonical_marker not in resp.body:
        errors.append(f"homepage ({url}): missing canonical URL {canonical_marker!r}")


def check_https_redirect(
    http_origin: str,
    expected_https_origin: str,
    timeout: float,
    errors: list[str],
) -> None:
    url = _join_origin(http_origin, "/")
    try:
        resp = fetch(url, timeout=timeout)
    except (URLError, TimeoutError, OSError) as exc:
        errors.append(f"https-redirect ({url}): request failed: {exc}")
        return

    if resp.status not in (301, 302, 307, 308):
        errors.append(f"https-redirect ({url}): expected 3xx redirect, got HTTP {resp.status}")
        return

    location = resp.headers.get("location", "").strip()
    if not location:
        errors.append(f"https-redirect ({url}): redirect missing Location header")
        return

    parsed = urlsplit(location)
    expected = urlsplit(expected_https_origin)
    if parsed.scheme.lower() != "https" or parsed.netloc.lower() != expected.netloc.lower():
        errors.append(
            f"https-redirect ({url}): expected redirect to {expected_https_origin}/, "
            f"got Location {location!r}"
        )


def check_llms(https_origin: str, expected_host: str, timeout: float, errors: list[str]) -> None:
    url = _join_origin(https_origin, "/llms.txt")
    try:
        resp = fetch(url, timeout=timeout)
    except (URLError, TimeoutError, OSError) as exc:
        errors.append(f"llms.txt ({url}): request failed: {exc}")
        return

    if resp.status != 200:
        errors.append(f"llms.txt ({url}): expected HTTP 200, got {resp.status}")
        return

    if not resp.body.lstrip().startswith("# MarkDev"):
        first_line = resp.body.strip().splitlines()[0] if resp.body.strip() else ""
        errors.append(
            f"llms.txt ({url}): expected content starting with '# MarkDev', "
            f"got {first_line!r}"
        )
    if f"https://{expected_host}/" not in resp.body:
        errors.append(f"llms.txt ({url}): missing canonical host reference 'https://{expected_host}/'")


def check_robots(https_origin: str, expected_host: str, timeout: float, errors: list[str]) -> None:
    url = _join_origin(https_origin, "/robots.txt")
    try:
        resp = fetch(url, timeout=timeout)
    except (URLError, TimeoutError, OSError) as exc:
        errors.append(f"robots.txt ({url}): request failed: {exc}")
        return

    if resp.status != 200:
        errors.append(f"robots.txt ({url}): expected HTTP 200, got {resp.status}")
        return

    if expected_host not in resp.body:
        errors.append(f"robots.txt ({url}): missing expected host {expected_host!r}")
    expected_sitemap = f"https://{expected_host}/sitemap.xml"
    if expected_sitemap not in resp.body:
        errors.append(f"robots.txt ({url}): missing sitemap URL {expected_sitemap!r}")


def check_sitemap(https_origin: str, expected_host: str, timeout: float, errors: list[str]) -> None:
    url = _join_origin(https_origin, "/sitemap.xml")
    try:
        resp = fetch(url, timeout=timeout)
    except (URLError, TimeoutError, OSError) as exc:
        errors.append(f"sitemap.xml ({url}): request failed: {exc}")
        return

    if resp.status != 200:
        errors.append(f"sitemap.xml ({url}): expected HTTP 200, got {resp.status}")
        return

    try:
        root = ET.fromstring(resp.body)
    except ET.ParseError as exc:
        errors.append(f"sitemap.xml ({url}): invalid XML: {exc}")
        return

    locs = [
        elem.text.strip()
        for elem in root.iter()
        if (elem.tag.endswith("}loc") or elem.tag == "loc") and elem.text and elem.text.strip()
    ]
    expected_loc = f"https://{expected_host}/"
    if expected_loc not in locs:
        errors.append(f"sitemap.xml ({url}): missing canonical <loc> {expected_loc!r} (found {locs!r})")


def check_not_found(
    https_origin: str,
    not_found_path: str,
    expected_host: str,
    timeout: float,
    errors: list[str],
) -> None:
    url = _join_origin(https_origin, not_found_path)
    try:
        resp = fetch(url, timeout=timeout)
    except (URLError, TimeoutError, OSError) as exc:
        errors.append(f"404 ({url}): request failed: {exc}")
        return

    if resp.status != 404:
        errors.append(f"404 ({url}): expected HTTP 404, got {resp.status}")
        return

    if NOT_FOUND_TITLE_MARKER not in resp.body:
        errors.append(
            f"404 ({url}): missing MarkDev 404 title marker {NOT_FOUND_TITLE_MARKER!r}"
        )
    if expected_host not in resp.body:
        errors.append(f"404 ({url}): missing expected host {expected_host!r} in 404 page")


def verify_live_site(
    *,
    https_origin: str = DEFAULT_HTTPS_ORIGIN,
    http_origin: str | None = DEFAULT_HTTP_ORIGIN,
    expected_host: str = DEFAULT_HOST,
    not_found_path: str = DEFAULT_NOT_FOUND_PATH,
    timeout: float = 15.0,
) -> list[str]:
    """Run all live endpoint checks and return a list of error messages."""
    errors: list[str] = []
    check_homepage(https_origin, expected_host, timeout, errors)
    if http_origin:
        check_https_redirect(http_origin, f"https://{expected_host}", timeout, errors)
    check_llms(https_origin, expected_host, timeout, errors)
    check_robots(https_origin, expected_host, timeout, errors)
    check_sitemap(https_origin, expected_host, timeout, errors)
    check_not_found(https_origin, not_found_path, expected_host, timeout, errors)
    return errors


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--https-origin",
        default=DEFAULT_HTTPS_ORIGIN,
        help=f"HTTPS origin to verify (default: {DEFAULT_HTTPS_ORIGIN})",
    )
    parser.add_argument(
        "--http-origin",
        default=DEFAULT_HTTP_ORIGIN,
        help=f"HTTP origin to verify HTTPS redirect (default: {DEFAULT_HTTP_ORIGIN}; pass '' to skip)",
    )
    parser.add_argument(
        "--expected-host",
        default=DEFAULT_HOST,
        help=f"Canonical hostname expected in content and redirect target (default: {DEFAULT_HOST})",
    )
    parser.add_argument(
        "--not-found-path",
        default=DEFAULT_NOT_FOUND_PATH,
        help=f"Unmapped path expected to return HTTP 404 (default: {DEFAULT_NOT_FOUND_PATH})",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=15.0,
        help="Per-request timeout in seconds (default: 15.0)",
    )
    parser.add_argument(
        "--retries",
        type=int,
        default=3,
        help="Total verification attempts before failing (default: 3)",
    )
    parser.add_argument(
        "--retry-delay",
        type=float,
        default=10.0,
        help="Delay in seconds between retries (default: 10.0)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    attempts = max(1, args.retries)
    errors: list[str] = []

    for attempt in range(1, attempts + 1):
        errors = verify_live_site(
            https_origin=args.https_origin,
            http_origin=args.http_origin or None,
            expected_host=args.expected_host,
            not_found_path=args.not_found_path,
            timeout=args.timeout,
        )
        if not errors:
            print(
                f"Live website verification passed for {args.https_origin} "
                f"(attempt {attempt}/{attempts})"
            )
            return 0
        if attempt < attempts:
            print(
                f"Attempt {attempt}/{attempts} failed with {len(errors)} error(s); "
                f"retrying in {args.retry_delay}s...",
                file=sys.stderr,
            )
            time.sleep(args.retry_delay)

    print("Live website verification failed:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
