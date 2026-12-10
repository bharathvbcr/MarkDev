"""Check the static site's local links, host-scoped metadata, and canonical repository doc targets."""

from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
import re
import sys
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
SITE = ROOT / "website"
CANONICAL_ORIGIN = "https://markdev.vbcr.dev/"
FORBIDDEN_HOST = "bharath.vbcr.dev"


class Page(HTMLParser):
    def __init__(self, body):
        super().__init__(convert_charrefs=True)
        self.ids = set()
        self.duplicates = []
        self.links = []
        self.tags = []
        self.title = False
        self.in_title = False
        self.canonical_urls = []
        self.og_urls = []
        self.feed(body)
        self.close()

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.tags.append(tag)
        self.in_title = tag == "title" or self.in_title
        if tag == "link" and attrs.get("rel") == "canonical" and "href" in attrs:
            self.canonical_urls.append(attrs["href"])
        if tag == "meta" and attrs.get("property") == "og:url" and "content" in attrs:
            self.og_urls.append(attrs["content"])
        if "id" in attrs:
            value = attrs["id"]
            if value in self.ids:
                self.duplicates.append(value)
            self.ids.add(value)
        for key in ("href", "src"):
            if key in attrs:
                self.links.append(attrs[key])

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False

    def handle_data(self, value):
        if self.in_title and value.strip():
            self.title = True


def check_host_scoped_files(errors):
    required_files = ("index.html", "404.html", "robots.txt", "sitemap.xml", "llms.txt")
    for name in required_files:
        path = SITE / name
        if not path.is_file():
            errors.append(f"Missing required website file: website/{name}")
            continue
        text = path.read_text()
        if FORBIDDEN_HOST in text.lower():
            errors.append(f"{name}: contains forbidden portfolio host {FORBIDDEN_HOST}")

    robots = SITE / "robots.txt"
    if robots.is_file():
        robots_text = robots.read_text()
        expected_sitemap = f"Sitemap: {CANONICAL_ORIGIN}sitemap.xml"
        if expected_sitemap not in robots_text:
            errors.append(f"robots.txt: missing {expected_sitemap!r}")

    sitemap = SITE / "sitemap.xml"
    if sitemap.is_file():
        try:
            tree = ET.fromstring(sitemap.read_text())
        except ET.ParseError as exc:
            errors.append(f"sitemap.xml: invalid XML ({exc})")
        else:
            locs = [
                (elem.text or "").strip()
                for elem in tree.iter()
                if elem.tag.endswith("loc")
            ]
            if CANONICAL_ORIGIN not in locs:
                errors.append(f"sitemap.xml: missing <loc>{CANONICAL_ORIGIN}</loc>")

    llms = SITE / "llms.txt"
    if llms.is_file():
        llms_text = llms.read_text()
        if "MarkDev" not in llms_text or CANONICAL_ORIGIN not in llms_text:
            errors.append(f"llms.txt: must reference MarkDev and {CANONICAL_ORIGIN}")


def main():
    errors = []
    pages = sorted(SITE.glob("*.html"))
    if not pages:
        errors.append("No website HTML pages found")
    checked = 0
    for path in pages:
        page = Page(path.read_text())
        if page.duplicates:
            errors.append(f"{path.name}: duplicate IDs {page.duplicates}")
        if not page.title or page.tags.count("h1") != 1 or page.tags.count("main") != 1:
            errors.append(f"{path.name}: needs a title, one h1, and one main landmark")
        if path.name == "index.html":
            if CANONICAL_ORIGIN not in page.canonical_urls:
                errors.append(f"{path.name}: missing canonical link {CANONICAL_ORIGIN}")
            if CANONICAL_ORIGIN not in page.og_urls:
                errors.append(f"{path.name}: missing og:url {CANONICAL_ORIGIN}")
        for raw in page.links:
            if not raw:
                errors.append(f"{path.name}: empty link")
                continue
            url = urlsplit(raw)
            if url.scheme or url.netloc:
                if url.netloc != "github.com" or not url.path.startswith("/bharathvbcr/MarkDev/blob/main/"):
                    continue
                target = ROOT / unquote(url.path.removeprefix("/bharathvbcr/MarkDev/blob/main/"))
            else:
                target = path.parent / unquote(url.path) if url.path else path
            target = target.resolve()
            checked += 1
            if not target.is_relative_to(ROOT) or not target.is_file():
                errors.append(f"{path.name}: missing or out-of-repository target {raw}")
                continue
            if url.fragment:
                fragment = unquote(url.fragment)
                if target.suffix == ".html":
                    ids = Page(target.read_text()).ids
                elif target.suffix == ".md":
                    # Current linked Markdown headings are plain text and unique.
                    headings = re.findall(r"^#{1,6} +(.+)$", target.read_text(), re.M)
                    ids = {re.sub(r"[^\w\- ]", "", heading.lower()).replace(" ", "-") for heading in headings}
                else:
                    errors.append(f"{path.name}: cannot verify fragment in {raw}")
                    continue
                if fragment not in ids:
                    errors.append(f"{path.name}: missing fragment {raw}")
    check_host_scoped_files(errors)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"Website: {len(pages)} page(s), {checked} local/repository targets checked; passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
