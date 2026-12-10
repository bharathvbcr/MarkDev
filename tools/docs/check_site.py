"""Check the static site's local links and its canonical repository doc targets."""

from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
import re
import sys
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
SITE = ROOT / "website"
VOID_TAGS = {
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
}


class Page(HTMLParser):
    def __init__(self, body):
        super().__init__(convert_charrefs=True)
        self.ids = set()
        self.duplicates = []
        self.links = []
        self.tags = []
        self.title = False
        self.in_title = False
        self.canonical = None
        self.og_url = None
        self.source_example_accessible_without_js = False
        self._stack = []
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
            if value == "source-example":
                in_details = any(parent_tag == "details" for parent_tag, _ in self._stack)
                any_hidden = "hidden" in attrs or any(
                    "hidden" in parent_attrs for _, parent_attrs in self._stack
                )
                self.source_example_accessible_without_js = in_details and not any_hidden
        if tag == "link":
            rels = {r.lower() for r in attrs.get("rel", "").split()}
            if "canonical" in rels and attrs.get("href"):
                self.canonical = attrs["href"].strip()
        if tag == "meta" and attrs.get("property", "").lower() == "og:url" and attrs.get("content"):
            self.og_url = attrs["content"].strip()
        for key in ("href", "src"):
            if key in attrs:
                self.links.append(attrs[key])
        if tag not in VOID_TAGS:
            self._stack.append((tag, attrs))

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False
        for index in range(len(self._stack) - 1, -1, -1):
            if self._stack[index][0] == tag:
                del self._stack[index:]
                break

    def handle_data(self, value):
        if self.in_title and value.strip():
            self.title = True


def check_crawler_files(canonical_url, errors):
    base = canonical_url.rstrip("/")
    expected_sitemap = f"{base}/sitemap.xml"

    robots_path = SITE / "robots.txt"
    if not robots_path.is_file():
        errors.append("website/robots.txt is missing")
    else:
        robots_text = robots_path.read_text()
        if "User-agent:" not in robots_text:
            errors.append("website/robots.txt: missing User-agent directive")
        if f"Sitemap: {expected_sitemap}" not in robots_text:
            errors.append(f"website/robots.txt: missing Sitemap: {expected_sitemap}")

    sitemap_path = SITE / "sitemap.xml"
    if not sitemap_path.is_file():
        errors.append("website/sitemap.xml is missing")
    else:
        try:
            tree = ET.fromstring(sitemap_path.read_text())
        except ET.ParseError as exc:
            errors.append(f"website/sitemap.xml: invalid XML: {exc}")
        else:
            locs = [
                elem.text.strip()
                for elem in tree.iter()
                if elem.tag.endswith("loc") and elem.text and elem.text.strip()
            ]
            if canonical_url not in locs:
                errors.append(f"website/sitemap.xml: missing <loc>{canonical_url}</loc>")

    llms_path = SITE / "llms.txt"
    if not llms_path.is_file():
        errors.append("website/llms.txt is missing")
    else:
        llms_text = llms_path.read_text().strip()
        if not llms_text:
            errors.append("website/llms.txt is empty")
        elif canonical_url not in llms_text:
            errors.append(f"website/llms.txt: missing canonical URL {canonical_url}")


def main():
    errors = []
    pages = sorted(SITE.glob("*.html"))
    if not pages:
        errors.append("No website HTML pages found")
    checked = 0
    index_canonical = None
    for path in pages:
        page = Page(path.read_text())
        if page.duplicates:
            errors.append(f"{path.name}: duplicate IDs {page.duplicates}")
        if not page.title or page.tags.count("h1") != 1 or page.tags.count("main") != 1:
            errors.append(f"{path.name}: needs a title, one h1, and one main landmark")
        if path.name == "index.html":
            if not page.canonical or not page.canonical.startswith(("https://", "http://")):
                errors.append(f"{path.name}: missing valid HTTP(S) <link rel=\"canonical\">")
            if not page.og_url or not page.og_url.startswith(("https://", "http://")):
                errors.append(f"{path.name}: missing valid HTTP(S) <meta property=\"og:url\">")
            if page.canonical and page.og_url and page.canonical != page.og_url:
                errors.append(
                    f"{path.name}: canonical ({page.canonical}) does not match og:url ({page.og_url})"
                )
            if not page.source_example_accessible_without_js:
                errors.append(
                    f"{path.name}: #source-example must be inside a non-hidden <details> disclosure without JS"
                )
            index_canonical = page.canonical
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
    if index_canonical:
        check_crawler_files(index_canonical, errors)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"Website: {len(pages)} page(s), {checked} local/repository targets checked; passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
