"""Check the static site's local links, publishing contracts, and canonical repository doc targets."""

from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
import xml.etree.ElementTree as ET
import re
import sys


ROOT = Path(__file__).resolve().parents[2]
SITE = ROOT / "website"
SITEMAP_NS = "{http://www.sitemaps.org/schemas/sitemap/0.9}"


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
        self.source_example_in_details = False
        self.source_example_hidden = False
        self.has_source_example = False
        self.table_count = 0
        self.unwrapped_tables = 0
        self._stack = []
        self.feed(body)
        self.close()

    def _has_ancestor(self, tag_name=None, class_name=None):
        for name, classes in self._stack:
            if tag_name is not None and name != tag_name:
                continue
            if class_name is not None and class_name not in classes:
                continue
            return True
        return False

    def handle_starttag(self, tag, attrs):
        attrs_dict = dict(attrs)
        classes = set(attrs_dict.get("class", "").split())
        self.tags.append(tag)
        self.in_title = tag == "title" or self.in_title
        if "id" in attrs_dict:
            value = attrs_dict["id"]
            if value in self.ids:
                self.duplicates.append(value)
            self.ids.add(value)
            if value == "source-example":
                self.has_source_example = True
                self.source_example_in_details = self._has_ancestor(tag_name="details")
                self.source_example_hidden = "hidden" in attrs_dict
        if tag == "link" and attrs_dict.get("rel") == "canonical":
            self.canonical = attrs_dict.get("href")
        if tag == "meta" and attrs_dict.get("property") == "og:url":
            self.og_url = attrs_dict.get("content")
        if tag == "table":
            self.table_count += 1
            if not self._has_ancestor(class_name="table-scroll"):
                self.unwrapped_tables += 1
        for key in ("href", "src"):
            if key in attrs_dict:
                self.links.append(attrs_dict[key])
        if tag not in {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"}:
            self._stack.append((tag, classes))

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False
        for idx in range(len(self._stack) - 1, -1, -1):
            if self._stack[idx][0] == tag:
                del self._stack[idx:]
                break

    def handle_data(self, value):
        if self.in_title and value.strip():
            self.title = True


def _is_http_origin(value):
    if not value:
        return False
    parts = urlsplit(value)
    return parts.scheme in ("http", "https") and bool(parts.netloc) and "@" not in parts.netloc


def check_publishing_contracts(site_dir, index_page, errors):
    canonical = index_page.canonical
    og_url = index_page.og_url
    if not _is_http_origin(canonical):
        errors.append("index.html: missing or invalid <link rel=\"canonical\"> URL")
    if not _is_http_origin(og_url):
        errors.append("index.html: missing or invalid <meta property=\"og:url\"> URL")
    if canonical and og_url and canonical != og_url:
        errors.append(f"index.html: canonical ({canonical}) does not match og:url ({og_url})")

    origin = canonical if _is_http_origin(canonical) else None
    if origin and not origin.endswith("/"):
        origin += "/"

    if not index_page.has_source_example:
        errors.append("index.html: missing #source-example element")
    else:
        if not index_page.source_example_in_details:
            errors.append("index.html: #source-example must be wrapped in a native <details> disclosure")
        if index_page.source_example_hidden:
            errors.append("index.html: #source-example must not be hidden without JavaScript")

    if index_page.table_count == 0:
        errors.append("index.html: expected at least one experiment table")
    elif index_page.unwrapped_tables:
        errors.append("index.html: every <table> must be wrapped inside a .table-scroll container")

    robots_path = site_dir / "robots.txt"
    sitemap_path = site_dir / "sitemap.xml"
    llms_path = site_dir / "llms.txt"

    for crawler_path in (robots_path, sitemap_path, llms_path):
        if not crawler_path.is_file() or not crawler_path.read_text(encoding="utf-8").strip():
            errors.append(f"{crawler_path.name}: missing or empty crawler file")

    if origin and robots_path.is_file():
        robots_text = robots_path.read_text(encoding="utf-8")
        expected_sitemap_line = f"Sitemap: {origin}sitemap.xml"
        if expected_sitemap_line not in robots_text:
            errors.append(f"robots.txt: expected `{expected_sitemap_line}`")

    if origin and sitemap_path.is_file():
        try:
            tree = ET.fromstring(sitemap_path.read_text(encoding="utf-8"))
        except ET.ParseError as exc:
            errors.append(f"sitemap.xml: invalid XML ({exc})")
        else:
            locs = [el.text.strip() for el in tree.findall(f".//{SITEMAP_NS}loc") if el.text]
            if origin not in locs:
                errors.append(f"sitemap.xml: missing <loc>{origin}</loc>")

    if origin and llms_path.is_file():
        llms_text = llms_path.read_text(encoding="utf-8")
        if origin not in llms_text:
            errors.append(f"llms.txt: missing origin reference `{origin}`")


def check_site(site_dir=SITE):
    errors = []
    pages = sorted(site_dir.glob("*.html"))
    if not pages:
        errors.append("No website HTML pages found")
    checked = 0
    index_page = None
    for path in pages:
        page = Page(path.read_text(encoding="utf-8"))
        if path.name == "index.html":
            index_page = page
        if page.duplicates:
            errors.append(f"{path.name}: duplicate IDs {page.duplicates}")
        if not page.title or page.tags.count("h1") != 1 or page.tags.count("main") != 1:
            errors.append(f"{path.name}: needs a title, one h1, and one main landmark")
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
    if index_page is not None:
        check_publishing_contracts(site_dir, index_page, errors)
    return pages, checked, errors


def main():
    site_dir = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else SITE
    pages, checked, errors = check_site(site_dir)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"Website: {len(pages)} page(s), {checked} local/repository targets checked; passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
