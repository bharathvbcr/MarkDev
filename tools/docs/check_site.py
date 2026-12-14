"""Check the static site's local links, canonical metadata, and repository doc targets."""

from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
import re
import sys
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
SITE = ROOT / "website"
RELEASE_TOOLS = ROOT / "tools" / "release"
if str(RELEASE_TOOLS) not in sys.path:
    sys.path.insert(0, str(RELEASE_TOOLS))

import release_metadata  # noqa: E402

CANONICAL_HOST = "markdev.vbcr.dev"
CANONICAL_ORIGIN = f"https://{CANONICAL_HOST}"
CANONICAL_URL = f"{CANONICAL_ORIGIN}/"
SITEMAP_URL = f"{CANONICAL_ORIGIN}/sitemap.xml"
REPO_BLOB_PREFIX = "/bharathvbcr/MarkDev/blob/main/"
VBCR_HOST_RE = re.compile(r"\b([a-z0-9-]+(?:\.[a-z0-9-]+)*\.vbcr\.dev)\b", re.I)
REPO_BLOB_URL_RE = re.compile(r"https://github\.com/bharathvbcr/MarkDev/blob/main/[^\s)>]+")


class Page(HTMLParser):
    def __init__(self, body):
        super().__init__(convert_charrefs=True)
        self.ids = set()
        self.duplicates = []
        self.links = []
        self.asset_links = []
        self.canonicals = []
        self.og_urls = []
        self.tags = []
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
            rel_tokens = attrs.get("rel", "").lower().split()
            if "canonical" in rel_tokens and "href" in attrs:
                self.canonicals.append(attrs["href"])
            if "stylesheet" in rel_tokens and "href" in attrs:
                self.asset_links.append(attrs["href"])
        if tag == "script" and "src" in attrs:
            self.asset_links.append(attrs["src"])
        if tag == "meta" and attrs.get("property", "").lower() == "og:url" and "content" in attrs:
            self.og_urls.append(attrs["content"])
        for key in ("href", "src"):
            if key in attrs:
                self.links.append(attrs[key])

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False

    def handle_data(self, value):
        if self.in_title and value.strip():
            self.title = True


def check_vbcr_hosts(label, text, errors):
    for match in VBCR_HOST_RE.finditer(text):
        host = match.group(1)
        if host.lower() != CANONICAL_HOST:
            errors.append(f"{label}: unexpected vbcr.dev host {host!r} (expected {CANONICAL_HOST!r})")


def check_target_and_fragment(label, raw, target, fragment, errors):
    target = target.resolve()
    if not target.is_relative_to(ROOT) or not target.is_file():
        errors.append(f"{label}: missing or out-of-repository target {raw}")
        return
    if fragment:
        fragment = unquote(fragment)
        if target.suffix == ".html":
            ids = Page(target.read_text()).ids
        elif target.suffix == ".md":
            # Current linked Markdown headings are plain text and unique.
            headings = re.findall(r"^#{1,6} +(.+)$", target.read_text(), re.M)
            ids = {re.sub(r"[^\w\- ]", "", heading.lower()).replace(" ", "-") for heading in headings}
        else:
            errors.append(f"{label}: cannot verify fragment in {raw}")
            return
        if fragment not in ids:
            errors.append(f"{label}: missing fragment {raw}")


def check_cname(errors):
    cname = SITE / "CNAME"
    if not cname.is_file():
        errors.append("CNAME: missing website/CNAME")
        return
    lines = [line.strip() for line in cname.read_text().splitlines() if line.strip()]
    if lines != [CANONICAL_HOST]:
        errors.append(f"CNAME: expected single line {CANONICAL_HOST!r}, got {lines!r}")


def check_robots(errors):
    robots = SITE / "robots.txt"
    if not robots.is_file():
        errors.append("robots.txt: missing website/robots.txt")
        return
    text = robots.read_text()
    check_vbcr_hosts("robots.txt", text, errors)
    hosts = []
    sitemaps = []
    for raw_line in text.splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if not line or ":" not in line:
            continue
        key, value = (part.strip() for part in line.split(":", 1))
        lowered = key.lower()
        if lowered == "host":
            hosts.append(value)
        elif lowered == "sitemap":
            sitemaps.append(value)
    if hosts != [CANONICAL_HOST]:
        errors.append(f"robots.txt: expected Host {CANONICAL_HOST!r}, got {hosts!r}")
    if sitemaps != [SITEMAP_URL]:
        errors.append(f"robots.txt: expected Sitemap {SITEMAP_URL!r}, got {sitemaps!r}")


def check_sitemap(errors):
    sitemap = SITE / "sitemap.xml"
    if not sitemap.is_file():
        errors.append("sitemap.xml: missing website/sitemap.xml")
        return
    text = sitemap.read_text()
    check_vbcr_hosts("sitemap.xml", text, errors)
    try:
        root = ET.fromstring(text)
    except ET.ParseError as exc:
        errors.append(f"sitemap.xml: invalid XML ({exc})")
        return
    locs = [
        elem.text.strip()
        for elem in root.iter()
        if elem.tag.endswith("}loc") or elem.tag == "loc"
        if elem.text and elem.text.strip()
    ]
    if not locs:
        errors.append("sitemap.xml: no <loc> entries found")
        return
    if CANONICAL_URL not in locs:
        errors.append(f"sitemap.xml: missing canonical URL {CANONICAL_URL!r}")
    for loc in locs:
        if not loc.startswith(CANONICAL_URL):
            errors.append(f"sitemap.xml: non-canonical <loc> {loc!r}")
        if loc.endswith("/404.html"):
            errors.append(f"sitemap.xml: must not index error page {loc!r}")


def check_llms(errors):
    llms = SITE / "llms.txt"
    if not llms.is_file():
        errors.append("llms.txt: missing website/llms.txt")
        return 0
    text = llms.read_text()
    if not text.strip():
        errors.append("llms.txt: file is empty")
        return 0
    check_vbcr_hosts("llms.txt", text, errors)
    if CANONICAL_URL not in text:
        errors.append(f"llms.txt: missing canonical URL {CANONICAL_URL!r}")
    checked = 0
    for raw in REPO_BLOB_URL_RE.findall(text):
        url = urlsplit(raw)
        target = ROOT / unquote(url.path.removeprefix(REPO_BLOB_PREFIX))
        check_target_and_fragment("llms.txt", raw, target, url.fragment, errors)
        checked += 1
    return checked


def check_release_metadata(errors):
    try:
        _manifest, website_data = release_metadata.validate_repository_consistency(ROOT)
    except release_metadata.MetadataError as exc:
        errors.append(f"release-metadata: {exc}")
        return

    index_path = SITE / "index.html"
    if not index_path.is_file():
        return
    current_html = index_path.read_text(encoding="utf-8")
    try:
        expected_html = release_metadata.render_website_index(current_html, website_data)
    except release_metadata.MetadataError as exc:
        errors.append(f"index.html: {exc}")
        return
    if current_html != expected_html:
        errors.append(
            "index.html: baked release metadata does not match website/release.json; "
            "run `python3 tools/release/release_metadata.py render-site`"
        )

    for rel_path in ("docs/releases/README.md", "docs/releases/v0.0.5.md"):
        doc_path = ROOT / rel_path
        if doc_path.is_file():
            doc_text = doc_path.read_text(encoding="utf-8")
            if re.search(r"\b(?:past|after)\s+tag\s+`?v0\.0\.5`?", doc_text, re.IGNORECASE):
                errors.append(f"{rel_path}: references nonexistent Git tag v0.0.5")


def main():
    errors = []
    pages = sorted(SITE.glob("*.html"))
    page_names = {path.name for path in pages}
    if not pages:
        errors.append("No website HTML pages found")
    for required in ("index.html", "404.html"):
        if required not in page_names:
            errors.append(f"{required}: missing required website/{required}")

    checked = 0
    for path in pages:
        body = path.read_text()
        check_vbcr_hosts(path.name, body, errors)
        page = Page(body)
        if page.duplicates:
            errors.append(f"{path.name}: duplicate IDs {page.duplicates}")
        if not page.title or page.tags.count("h1") != 1 or page.tags.count("main") != 1:
            errors.append(f"{path.name}: needs a title, one h1, and one main landmark")
        if path.name == "index.html":
            if page.canonicals != [CANONICAL_URL]:
                errors.append(
                    f"{path.name}: expected rel='canonical' {CANONICAL_URL!r}, got {page.canonicals!r}"
                )
            if page.og_urls != [CANONICAL_URL]:
                errors.append(
                    f"{path.name}: expected og:url {CANONICAL_URL!r}, got {page.og_urls!r}"
                )
            for asset in page.asset_links:
                asset_url = urlsplit(asset)
                if asset_url.scheme or asset_url.netloc or asset.startswith("/"):
                    errors.append(f"{path.name}: local asset path must stay relative ({asset!r})")
        for raw in page.links:
            if not raw:
                errors.append(f"{path.name}: empty link")
                continue
            url = urlsplit(raw)
            if url.scheme or url.netloc:
                if url.netloc != "github.com" or not url.path.startswith(REPO_BLOB_PREFIX):
                    continue
                target = ROOT / unquote(url.path.removeprefix(REPO_BLOB_PREFIX))
            elif url.path.startswith("/"):
                rel_path = unquote(url.path.lstrip("/"))
                target = SITE / (rel_path or "index.html")
            else:
                target = path.parent / unquote(url.path) if url.path else path
            checked += 1
            check_target_and_fragment(path.name, raw, target, url.fragment, errors)

    check_cname(errors)
    check_robots(errors)
    check_sitemap(errors)
    checked += check_llms(errors)
    check_release_metadata(errors)

    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(
        f"Website: {len(pages)} page(s), {checked} local/repository targets, "
        f"and publishing metadata ({CANONICAL_HOST}) checked; passed"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
