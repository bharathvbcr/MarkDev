"""Post-deploy live route and header smoke test for markdev.vbcr.dev."""

import argparse
import sys
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET


CANONICAL_ORIGIN = "https://markdev.vbcr.dev"
CANONICAL_URL = f"{CANONICAL_ORIGIN}/"
FORBIDDEN_HOST = "bharath.vbcr.dev"
SITEMAP_NS = {"sm": "http://www.sitemaps.org/schemas/sitemap/0.9"}


def fetch(url, timeout=15):
    req = urllib.request.Request(
        url,
        headers={"User-Agent": "MarkDev-Site-SmokeTest/1.0"},
        method="GET",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status = resp.status
            headers = {k.lower(): v for k, v in resp.headers.items()}
            body = resp.read().decode("utf-8", errors="replace")
            return status, headers, body
    except urllib.error.HTTPError as exc:
        headers = {k.lower(): v for k, v in exc.headers.items()} if exc.headers else {}
        body = exc.read().decode("utf-8", errors="replace") if exc.fp else ""
        return exc.code, headers, body


def check_security_headers(path, headers, require_hsts=True):
    errors = []
    if require_hsts:
        hsts = headers.get("strict-transport-security", "")
        if "max-age=" not in hsts:
            errors.append(f"{path}: missing Strict-Transport-Security header")
    csp = headers.get("content-security-policy", "")
    if "script-src 'self'" not in csp or "style-src 'self'" not in csp:
        errors.append(f"{path}: missing expected Content-Security-Policy header (got {csp!r})")
    if headers.get("x-content-type-options", "").lower() != "nosniff":
        errors.append(f"{path}: missing X-Content-Type-Options: nosniff")
    return errors


def verify_site(base_url, require_hsts=True, timeout=15):
    base = base_url.rstrip("/")
    errors = []

    # 1. Homepage (/)
    status, headers, body = fetch(f"{base}/", timeout=timeout)
    if status != 200:
        errors.append(f"/: expected HTTP 200, got {status}")
    else:
        errors.extend(check_security_headers("/", headers, require_hsts=require_hsts))
        if "MarkDev" not in body:
            errors.append("/: response body does not contain 'MarkDev'")
        if f'<link rel="canonical" href="{CANONICAL_URL}">' not in body:
            errors.append(f"/: missing canonical link tag for {CANONICAL_URL}")
        if f'<meta property="og:url" content="{CANONICAL_URL}">' not in body:
            errors.append(f"/: missing og:url meta tag for {CANONICAL_URL}")
        if FORBIDDEN_HOST in body.lower():
            errors.append(f"/: contains forbidden host reference {FORBIDDEN_HOST!r}")

    # 2. robots.txt
    status, headers, body = fetch(f"{base}/robots.txt", timeout=timeout)
    if status != 200:
        errors.append(f"/robots.txt: expected HTTP 200, got {status}")
    else:
        errors.extend(check_security_headers("/robots.txt", headers, require_hsts=require_hsts))
        if f"Sitemap: {CANONICAL_ORIGIN}/sitemap.xml" not in body:
            errors.append(f"/robots.txt: missing 'Sitemap: {CANONICAL_ORIGIN}/sitemap.xml'")
        if FORBIDDEN_HOST in body.lower():
            errors.append(f"/robots.txt: contains forbidden host reference {FORBIDDEN_HOST!r}")

    # 3. sitemap.xml
    status, headers, body = fetch(f"{base}/sitemap.xml", timeout=timeout)
    if status != 200:
        errors.append(f"/sitemap.xml: expected HTTP 200, got {status}")
    else:
        errors.extend(check_security_headers("/sitemap.xml", headers, require_hsts=require_hsts))
        if FORBIDDEN_HOST in body.lower():
            errors.append(f"/sitemap.xml: contains forbidden host reference {FORBIDDEN_HOST!r}")
        try:
            tree = ET.fromstring(body)
            locs = [el.text.strip() for el in tree.findall("sm:url/sm:loc", SITEMAP_NS) if el.text]
            if CANONICAL_URL not in locs:
                errors.append(f"/sitemap.xml: missing <loc>{CANONICAL_URL}</loc>")
            for loc in locs:
                if not loc.startswith(CANONICAL_URL):
                    errors.append(f"/sitemap.xml: non-canonical <loc> {loc!r}")
        except ET.ParseError as exc:
            errors.append(f"/sitemap.xml: invalid XML ({exc})")

    # 4. llms.txt
    status, headers, body = fetch(f"{base}/llms.txt", timeout=timeout)
    if status != 200:
        errors.append(f"/llms.txt: expected HTTP 200, got {status}")
    else:
        errors.extend(check_security_headers("/llms.txt", headers, require_hsts=require_hsts))
        if "MarkDev" not in body or CANONICAL_URL not in body:
            errors.append(f"/llms.txt: missing MarkDev summary or canonical URL {CANONICAL_URL}")
        if FORBIDDEN_HOST in body.lower():
            errors.append(f"/llms.txt: contains forbidden host reference {FORBIDDEN_HOST!r}")

    # 5. Unknown paths must return HTTP 404 with MarkDev 404.html and explicit cache + security headers
    for unknown_path in ("/markdev", "/waylode"):
        status, headers, body = fetch(f"{base}{unknown_path}", timeout=timeout)
        if status != 404:
            errors.append(f"{unknown_path}: expected HTTP 404, got {status}")
        errors.extend(check_security_headers(unknown_path, headers, require_hsts=require_hsts))
        if "cache-control" not in headers:
            errors.append(f"{unknown_path}: missing explicit Cache-Control header")
        if "MarkDev" not in body or "Page not found" not in body:
            errors.append(f"{unknown_path}: response does not appear to be MarkDev 404.html")
        if FORBIDDEN_HOST in body.lower():
            errors.append(f"{unknown_path}: contains forbidden host reference {FORBIDDEN_HOST!r}")

    return errors


def main(argv=None):
    parser = argparse.ArgumentParser(description="Verify live MarkDev static website routes and headers.")
    parser.add_argument(
        "--base-url",
        default=CANONICAL_ORIGIN,
        help=f"Base URL to verify (default: {CANONICAL_ORIGIN})",
    )
    parser.add_argument(
        "--retries",
        type=int,
        default=1,
        help="Number of attempts before failing (useful right after edge deployment)",
    )
    parser.add_argument(
        "--retry-delay",
        type=float,
        default=5.0,
        help="Seconds to wait between retries",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=15.0,
        help="Per-request HTTP timeout in seconds",
    )
    parser.add_argument(
        "--skip-hsts",
        action="store_true",
        help="Skip Strict-Transport-Security assertion (for local HTTP testing only)",
    )
    args = parser.parse_args(argv)

    require_hsts = not args.skip_hsts and args.base_url.startswith("https://")
    last_errors = []
    for attempt in range(1, max(1, args.retries) + 1):
        try:
            last_errors = verify_site(args.base_url, require_hsts=require_hsts, timeout=args.timeout)
        except Exception as exc:  # noqa: BLE001
            last_errors = [f"request error: {exc}"]
        if not last_errors:
            print(f"Smoke test passed for {args.base_url} (attempt {attempt}/{args.retries})")
            return 0
        if attempt < args.retries:
            print(
                f"Attempt {attempt}/{args.retries} failed for {args.base_url}; retrying in {args.retry_delay}s...",
                file=sys.stderr,
            )
            time.sleep(args.retry_delay)

    print(f"Smoke test failed for {args.base_url}:", file=sys.stderr)
    for err in last_errors:
        print(f"  - {err}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
