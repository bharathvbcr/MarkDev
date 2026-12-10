"""Check the static site's local links, canonical metadata, crawler files, and edge rules."""

from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
import re
import sys
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
SITE = ROOT / "website"
CANONICAL_ORIGIN = "https://markdev.vbcr.dev"
CANONICAL_URL = f"{CANONICAL_ORIGIN}/"
FORBIDDEN_HOST = "bharath.vbcr.dev"
REPO_BLOB_PREFIX = "/bharathvbcr/MarkDev/blob/main/"
VALID_REDIRECT_CODES = {"200", "301", "302", "303", "307", "308"}
SITEMAP_NS = {"sm": "http://www.sitemaps.org/schemas/sitemap/0.9"}


class Page(HTMLParser):
    def __init__(self, body):
        super().__init__(convert_charrefs=True)
        self.ids = set()
        self.duplicates = []
        self.links = []
        self.tags = []
        self.canonical_hrefs = []
        self.meta_properties = {}
        self.meta_names = {}
        self.title = False
        self.in_title = False
        self.feed(body)
        self.close()

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.tags.append(tag)
        self.in_title = tag == "title" or self.in_title
        if "id" in attrs:
            value = attrs["id"]
            if value in self.ids:
                self.duplicates.append(value)
            self.ids.add(value)
        if tag == "link":
            rel_tokens = {token.lower() for token in attrs.get("rel", "").split()}
            if "canonical" in rel_tokens and "href" in attrs:
                self.canonical_hrefs.append(attrs["href"])
        if tag == "meta":
            content = attrs.get("content", "")
            if "property" in attrs:
                self.meta_properties[attrs["property"].lower()] = content
            if "name" in attrs:
                self.meta_names[attrs["name"].lower()] = content
        for key in ("href", "src"):
            if key in attrs:
                self.links.append(attrs[key])

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False

    def handle_data(self, value):
        if self.in_title and value.strip():
            self.title = True


def resolve_local_or_repo_target(page_path, raw, site_dir=SITE, root_dir=ROOT):
    url = urlsplit(raw)
    if url.scheme or url.netloc:
        if url.netloc != "github.com" or not url.path.startswith(REPO_BLOB_PREFIX):
            return None, url.fragment
        target = root_dir / unquote(url.path.removeprefix(REPO_BLOB_PREFIX))
    elif url.path.startswith("/"):
        rel = unquote(url.path.lstrip("/"))
        target = site_dir / ("index.html" if not rel else rel)
    else:
        target = page_path.parent / unquote(url.path) if url.path else page_path
    return target.resolve(), url.fragment


def parse_headers_file(text):
    rules = {}
    current_path = None
    for lineno, raw_line in enumerate(text.splitlines(), start=1):
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if not raw_line[0].isspace():
            current_path = stripped
            rules.setdefault(current_path, {})
            continue
        if current_path is None:
            raise ValueError(f"_headers:{lineno}: header line appears before any path rule")
        if ":" not in stripped:
            raise ValueError(f"_headers:{lineno}: malformed header line {stripped!r}")
        name, value = stripped.split(":", 1)
        rules[current_path][name.strip().lower()] = value.strip()
    return rules


def check_crawler_and_edge_files(site_dir=SITE, root_dir=ROOT):
    errors = []

    required_files = [
        "index.html",
        "404.html",
        "robots.txt",
        "sitemap.xml",
        "llms.txt",
        "_headers",
        "_redirects",
    ]
    for name in required_files:
        if not (site_dir / name).is_file():
            errors.append(f"website/{name}: missing required file")

    # Ensure no published website asset references the unrelated personal portfolio host.
    for path in sorted(site_dir.rglob("*")):
        if not path.is_file() or path.name == "README.md":
            continue
        content = path.read_text(encoding="utf-8")
        if FORBIDDEN_HOST in content.lower():
            errors.append(f"{path.name}: contains forbidden host reference {FORBIDDEN_HOST!r}")

    robots_path = site_dir / "robots.txt"
    if robots_path.is_file():
        robots_text = robots_path.read_text(encoding="utf-8")
        expected_sitemap = f"Sitemap: {CANONICAL_ORIGIN}/sitemap.xml"
        if expected_sitemap not in robots_text.splitlines():
            errors.append(f"robots.txt: missing '{expected_sitemap}'")
        if not any(line.strip().lower().startswith("user-agent:") for line in robots_text.splitlines()):
            errors.append("robots.txt: missing User-agent directive")

    sitemap_path = site_dir / "sitemap.xml"
    if sitemap_path.is_file():
        try:
            tree = ET.fromstring(sitemap_path.read_text(encoding="utf-8"))
        except ET.ParseError as exc:
            errors.append(f"sitemap.xml: invalid XML ({exc})")
        else:
            locs = [el.text.strip() for el in tree.findall("sm:url/sm:loc", SITEMAP_NS) if el.text]
            if not locs:
                errors.append("sitemap.xml: no <loc> entries found")
            if CANONICAL_URL not in locs:
                errors.append(f"sitemap.xml: missing canonical URL {CANONICAL_URL}")
            for loc in locs:
                if not loc.startswith(CANONICAL_URL):
                    errors.append(f"sitemap.xml: non-canonical <loc> {loc!r}")

    llms_path = site_dir / "llms.txt"
    if llms_path.is_file():
        llms_text = llms_path.read_text(encoding="utf-8")
        if "MarkDev" not in llms_text:
            errors.append("llms.txt: missing MarkDev product summary")
        if CANONICAL_URL not in llms_text:
            errors.append(f"llms.txt: missing canonical URL {CANONICAL_URL}")
        for match in re.findall(r"https://github\.com/bharathvbcr/MarkDev/blob/main/[^\s)>\"]+", llms_text):
            target, _ = resolve_local_or_repo_target(llms_path, match, site_dir=site_dir, root_dir=root_dir)
            if target is None or not target.is_relative_to(root_dir) or not target.is_file():
                errors.append(f"llms.txt: missing repository target {match}")

    headers_path = site_dir / "_headers"
    if headers_path.is_file():
        try:
            rules = parse_headers_file(headers_path.read_text(encoding="utf-8"))
        except ValueError as exc:
            errors.append(str(exc))
        else:
            global_headers = rules.get("/*", {})
            hsts = global_headers.get("strict-transport-security", "")
            if "max-age=" not in hsts:
                errors.append("_headers: /* missing Strict-Transport-Security max-age")
            csp = global_headers.get("content-security-policy", "")
            if "script-src 'self'" not in csp or "style-src 'self'" not in csp:
                errors.append("_headers: /* Content-Security-Policy must allow local script-src 'self' and style-src 'self'")
            if "'unsafe-inline'" in csp or "'unsafe-eval'" in csp:
                errors.append("_headers: /* Content-Security-Policy must not allow unsafe-inline or unsafe-eval")
            if global_headers.get("x-content-type-options", "").lower() != "nosniff":
                errors.append("_headers: /* missing X-Content-Type-Options: nosniff")
            if "cache-control" not in global_headers:
                errors.append("_headers: /* missing explicit Cache-Control header")
            not_found_headers = rules.get("/404.html", {})
            if "cache-control" not in not_found_headers:
                errors.append("_headers: /404.html missing explicit Cache-Control header")

    redirects_path = site_dir / "_redirects"
    if redirects_path.is_file():
        for lineno, raw_line in enumerate(redirects_path.read_text(encoding="utf-8").splitlines(), start=1):
            stripped = raw_line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            parts = stripped.split()
            if len(parts) not in (2, 3):
                errors.append(f"_redirects:{lineno}: expected '<source> <dest> [status]', got {stripped!r}")
                continue
            source, dest = parts[0], parts[1]
            status = parts[2] if len(parts) == 3 else "301"
            if status not in VALID_REDIRECT_CODES:
                errors.append(f"_redirects:{lineno}: unsupported Cloudflare Pages redirect status {status!r}")
            if status == "200" and ("*" in source) and dest in ("/", "/index.html", "index.html"):
                errors.append(f"_redirects:{lineno}: catch-all SPA fallback rewrite is forbidden ({stripped!r})")

    return errors


def check_site(site_dir=SITE, root_dir=ROOT):
    errors = []
    pages = sorted(site_dir.glob("*.html"))
    if not pages:
        errors.append("No website HTML pages found")
    checked = 0
    for path in pages:
        page = Page(path.read_text(encoding="utf-8"))
        if page.duplicates:
            errors.append(f"{path.name}: duplicate IDs {page.duplicates}")
        if not page.title or page.tags.count("h1") != 1 or page.tags.count("main") != 1:
            errors.append(f"{path.name}: needs a title, one h1, and one main landmark")

        if path.name == "index.html":
            if CANONICAL_URL not in page.canonical_hrefs:
                errors.append(f"index.html: missing <link rel=\"canonical\" href=\"{CANONICAL_URL}\">")
            if page.meta_properties.get("og:url") != CANONICAL_URL:
                errors.append(f"index.html: missing <meta property=\"og:url\" content=\"{CANONICAL_URL}\">")

        if path.name == "404.html":
            robots_meta = page.meta_names.get("robots", "").lower()
            if "noindex" not in robots_meta:
                errors.append("404.html: missing <meta name=\"robots\" content=\"noindex\">")
            if "/" not in page.links and "index.html" not in page.links:
                errors.append("404.html: must include a link back to the homepage")

        for raw in page.links:
            if not raw:
                errors.append(f"{path.name}: empty link")
                continue
            target, fragment = resolve_local_or_repo_target(path, raw, site_dir=site_dir, root_dir=root_dir)
            if target is None:
                continue
            checked += 1
            if not target.is_relative_to(root_dir) or not target.is_file():
                errors.append(f"{path.name}: missing or out-of-repository target {raw}")
                continue
            if fragment:
                fragment = unquote(fragment)
                if target.suffix == ".html":
                    ids = Page(target.read_text(encoding="utf-8")).ids
                elif target.suffix == ".md":
                    # Current linked Markdown headings are plain text and unique.
                    headings = re.findall(r"^#{1,6} +(.+)$", target.read_text(encoding="utf-8"), re.M)
                    ids = {re.sub(r"[^\w\- ]", "", heading.lower()).replace(" ", "-") for heading in headings}
                else:
                    errors.append(f"{path.name}: cannot verify fragment in {raw}")
                    continue
                if fragment not in ids:
                    errors.append(f"{path.name}: missing fragment {raw}")

    errors.extend(check_crawler_and_edge_files(site_dir=site_dir, root_dir=root_dir))
    return errors, len(pages), checked


def main():
    errors, page_count, checked = check_site()
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"Website: {page_count} page(s), {checked} local/repository targets, crawler and edge rules checked; passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
