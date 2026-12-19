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

GENERIC_ARIA_LABEL_TAGS = frozenset({"div", "span"})
DISALLOWED_GENERIC_ROLES = frozenset({"", "generic", "none", "presentation"})
DECORATIVE_GLYPHS = ("⌑", "▤", "·")
VOID_TAGS = frozenset({
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
})
NON_VISIBLE_TEXT_TAGS = frozenset({"script", "style", "title"})
CSS_COMMENT_RE = re.compile(r"/\*.*?\*/", re.S)
FONT_PX_DECL_RE = re.compile(r"(?<![-\w])(font(?:-size)?)\s*:\s*([^;{}]+)", re.I)
PX_VALUE_RE = re.compile(r"\b\d+(?:\.\d+)?px\b", re.I)
VAR_RE = re.compile(r"^var\(\s*(--[a-z0-9-]+)\s*(?:,\s*(.+))?\)$", re.I)
HEX_COLOR_RE = re.compile(r"^#([0-9a-f]{3}|[0-9a-f]{6})$", re.I)
RGB_COLOR_RE = re.compile(
    r"^rgba?\(\s*(\d+(?:\.\d+)?)\s*[\s,]\s*(\d+(?:\.\d+)?)\s*[\s,]\s*(\d+(?:\.\d+)?)"
    r"(?:\s*(?:/|,)\s*(\d+(?:\.\d+)?)(%?))?\s*\)$",
    re.I,
)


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
        self.aria_violations = []
        self.unhidden_glyphs = []
        self.title = False
        self.in_title = False
        self._tag_stack = []
        self._aria_hidden_depth = 0
        self._non_visible_depth = 0
        self.feed(body)
        self.close()

    def _record_starttag(self, tag, attrs, is_self_closing=False):
        attrs = dict(attrs)
        self.tags.append(tag)
        if not is_self_closing:
            self.in_title = tag == "title" or self.in_title
        if "id" in attrs:
            value = attrs["id"]
            if value in self.ids:
                self.duplicates.append(value)
            self.ids.add(value)
        if tag in GENERIC_ARIA_LABEL_TAGS and ("aria-label" in attrs or "aria-labelledby" in attrs):
            role = (attrs.get("role") or "").strip().lower()
            if role in DISALLOWED_GENERIC_ROLES:
                line, _ = self.getpos()
                self.aria_violations.append(
                    f"line {line}: prohibited aria-label/aria-labelledby on generic <{tag}> without an allowed ARIA role"
                )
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
        if not is_self_closing and tag not in VOID_TAGS:
            is_hidden = (attrs.get("aria-hidden") or "").strip().lower() == "true"
            is_non_visible = tag in NON_VISIBLE_TEXT_TAGS
            self._tag_stack.append((tag, is_hidden, is_non_visible))
            if is_hidden:
                self._aria_hidden_depth += 1
            if is_non_visible:
                self._non_visible_depth += 1

    def handle_starttag(self, tag, attrs):
        self._record_starttag(tag, attrs, is_self_closing=False)

    def handle_startendtag(self, tag, attrs):
        self._record_starttag(tag, attrs, is_self_closing=True)

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False
        for idx in range(len(self._tag_stack) - 1, -1, -1):
            if self._tag_stack[idx][0] == tag:
                for _t, is_hidden, is_non_visible in self._tag_stack[idx:]:
                    if is_hidden:
                        self._aria_hidden_depth -= 1
                    if is_non_visible:
                        self._non_visible_depth -= 1
                del self._tag_stack[idx:]
                break

    def handle_data(self, value):
        if self.in_title and value.strip():
            self.title = True
        if self._aria_hidden_depth == 0 and self._non_visible_depth == 0:
            for glyph in DECORATIVE_GLYPHS:
                if glyph in value:
                    line, _ = self.getpos()
                    self.unhidden_glyphs.append(
                        f"line {line}: decorative glyph {glyph!r} must be wrapped in aria-hidden=\"true\""
                    )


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


def _iter_css_blocks(css_text):
    """Yield (prelude, body) pairs for top-level CSS blocks.

    A block-form `@layer name { ... }` only assigns its contents to a cascade
    layer; the rules inside apply exactly as if they were top level. So the
    wrapper itself is not yielded — its contents are, recursively — or every
    token block and media query written inside a layer would be invisible to
    the checks below.
    """
    for prelude, body in _iter_raw_css_blocks(css_text):
        if re.match(r"@layer\b", prelude, re.I):
            yield from _iter_css_blocks(body)
        else:
            yield prelude, body


def _iter_raw_css_blocks(css_text):
    """Yield (prelude, body) pairs for the literal top-level blocks of css_text."""
    idx = 0
    length = len(css_text)
    while idx < length:
        brace = css_text.find("{", idx)
        if brace == -1:
            break
        # A statement at-rule (`@layer a, b;`, `@import ...;`) ends at its
        # semicolon and is not part of the next block's prelude.
        prelude = css_text[idx:brace].rsplit(";", 1)[-1].strip()
        depth = 1
        pos = brace + 1
        while pos < length and depth > 0:
            ch = css_text[pos]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
            pos += 1
        body = css_text[brace + 1 : pos - 1]
        yield prelude, body
        idx = pos


def _parse_root_tokens(css_text):
    """Extract --custom-property declarations from :root blocks."""
    tokens = {}
    for prelude, body in _iter_css_blocks(css_text):
        selectors = [part.strip() for part in prelude.split(",")]
        if ":root" in selectors:
            for decl in body.split(";"):
                if ":" not in decl:
                    continue
                name, value = decl.split(":", 1)
                name = name.strip()
                value = value.strip()
                if name.startswith("--") and value:
                    tokens[name] = value
    return tokens


def _parse_color(raw, tokens, _seen=None):
    """Resolve CSS var() and parse hex or rgb()/rgba() color into (r, g, b, alpha)."""
    if raw is None:
        return None
    value = raw.strip()
    seen = set() if _seen is None else _seen
    var_match = VAR_RE.fullmatch(value)
    if var_match:
        token_name = var_match.group(1)
        fallback = var_match.group(2)
        if token_name in seen:
            return None
        if token_name in tokens:
            return _parse_color(tokens[token_name], tokens, seen | {token_name})
        if fallback:
            return _parse_color(fallback, tokens, seen | {token_name})
        return None
    hex_match = HEX_COLOR_RE.fullmatch(value)
    if hex_match:
        digits = hex_match.group(1)
        if len(digits) == 3:
            r, g, b = (int(ch * 2, 16) for ch in digits)
        else:
            r, g, b = (int(digits[i : i + 2], 16) for i in (0, 2, 4))
        return (float(r), float(g), float(b), 1.0)
    rgb_match = RGB_COLOR_RE.fullmatch(value)
    if rgb_match:
        r, g, b = (float(rgb_match.group(i)) for i in (1, 2, 3))
        if rgb_match.group(4) is None:
            alpha = 1.0
        else:
            alpha = float(rgb_match.group(4))
            if rgb_match.group(5) == "%":
                alpha /= 100.0
        return (r, g, b, alpha)
    return None


def _composite(fg, bg):
    """Alpha-composite fg (r, g, b, a) over opaque bg (r, g, b[, a])."""
    alpha = fg[3]
    return (
        fg[0] * alpha + bg[0] * (1.0 - alpha),
        fg[1] * alpha + bg[1] * (1.0 - alpha),
        fg[2] * alpha + bg[2] * (1.0 - alpha),
        1.0,
    )


def _relative_luminance(rgb):
    def channel(value):
        c = value / 255.0
        return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4

    return 0.2126 * channel(rgb[0]) + 0.7152 * channel(rgb[1]) + 0.0722 * channel(rgb[2])


def contrast_ratio(rgb1, rgb2):
    """Return WCAG 2.2 contrast ratio between two opaque RGB tuples."""
    l1 = _relative_luminance(rgb1)
    l2 = _relative_luminance(rgb2)
    lighter = max(l1, l2)
    darker = min(l1, l2)
    return (lighter + 0.05) / (darker + 0.05)


def _resolve_surface(token_name, tokens, base_rgb):
    parsed = _parse_color(f"var({token_name})", tokens)
    if parsed is None:
        return None
    if parsed[3] < 1.0:
        return _composite(parsed, base_rgb)
    return parsed


def _check_contrast_pair(label, mode, pair_desc, fg_rgb, bg_rgb, minimum, errors):
    if fg_rgb is None or bg_rgb is None:
        errors.append(f"{label}: [{mode}] could not resolve colors for {pair_desc}")
        return
    ratio = contrast_ratio(fg_rgb, bg_rgb)
    if ratio < minimum:
        errors.append(
            f"{label}: [{mode}] {pair_desc} contrast {ratio:.2f}:1 is below WCAG minimum {minimum:.2f}:1"
        )


def check_css_accessibility(css_text, errors, label="styles.css"):
    """Validate WCAG 2.2 contrast ratios, rem font sizing, forced-colors, and print resets."""
    stripped = CSS_COMMENT_RE.sub("", css_text)

    # 1. Reject fixed px values in font-size and font shorthand declarations.
    for match in FONT_PX_DECL_RE.finditer(stripped):
        prop, value = match.group(1), match.group(2).strip()
        if PX_VALUE_RE.search(value):
            errors.append(f"{label}: fixed px font size not allowed ({prop}: {value})")

    # 2. Parse top-level and @media blocks.
    light_tokens = _parse_root_tokens(stripped)
    dark_tokens = {}
    hc_light_tokens = {}
    hc_dark_tokens = {}
    print_tokens = {}
    forced_colors_bodies = []
    has_scoped_dark = False
    has_print_block = False

    for prelude, body in _iter_css_blocks(stripped):
        lower_prelude = " ".join(prelude.lower().split())
        if not lower_prelude.startswith("@media"):
            continue
        if "prefers-color-scheme" in lower_prelude and "dark" in lower_prelude:
            if not re.search(r"@media\b[^{]*\bscreen\b", lower_prelude):
                errors.append(
                    f"{label}: dark color scheme media query must be scoped to screen ({prelude})"
                )
            if "prefers-contrast" in lower_prelude and "more" in lower_prelude:
                hc_dark_tokens.update(_parse_root_tokens(body))
            else:
                has_scoped_dark = True
                dark_tokens.update(_parse_root_tokens(body))
        elif "prefers-contrast" in lower_prelude and "more" in lower_prelude:
            hc_light_tokens.update(_parse_root_tokens(body))
        elif "forced-colors" in lower_prelude and "active" in lower_prelude:
            forced_colors_bodies.append(body)
        elif re.search(r"\bprint\b", lower_prelude):
            has_print_block = True
            print_tokens.update(_parse_root_tokens(body))

    if not has_scoped_dark:
        errors.append(f"{label}: missing @media screen and (prefers-color-scheme: dark) token block")

    # 3. Verify @media (forced-colors: active) coverage.
    if not forced_colors_bodies:
        errors.append(f"{label}: missing @media (forced-colors: active) block")
    else:
        fc_combined = "\n".join(forced_colors_bodies)
        for required_snippet in ("forced-color-adjust", "ButtonBorder", "Highlight", "CanvasText"):
            if required_snippet.lower() not in fc_combined.lower():
                errors.append(
                    f"{label}: @media (forced-colors: active) missing required rule/color {required_snippet!r}"
                )

    # 4. Verify .demo-controls uses --control-border and active state has an accent border.
    if not re.search(r"\.demo-controls\s*\{[^}]*var\(--control-border\)", stripped, re.S):
        errors.append(f"{label}: .demo-controls must use var(--control-border) for boundary contrast")
    if not re.search(
        r"\.demo-controls\s+button\[aria-pressed=['\"]?true['\"]?\]\s*\{[^}]*border[^;]*var\(--accent\)",
        stripped,
        re.S,
    ):
        errors.append(
            f"{label}: .demo-controls button[aria-pressed=true] must declare a var(--accent) border"
        )

    # 5. Contrast checks across light, dark, high-contrast, and print modes.
    white = (255.0, 255.0, 255.0, 1.0)
    light_bg = _parse_color("var(--background)", light_tokens)
    if light_bg is None:
        errors.append(f"{label}: missing --background token in :root")
    else:
        light_surface = _resolve_surface("--surface", light_tokens, light_bg)
        light_panel = _resolve_surface("--panel", light_tokens, light_bg)
        light_glass = _resolve_surface("--glass", light_tokens, light_bg)
        light_ink = _parse_color("var(--ink)", light_tokens)
        light_muted = _parse_color("var(--muted)", light_tokens)
        light_accent = _parse_color("var(--accent)", light_tokens)
        light_accent_fill = _parse_color("var(--accent-fill)", light_tokens)
        light_ctrl_border = _parse_color("var(--control-border)", light_tokens)
        light_sel_glass = _resolve_surface("--selection", light_tokens, light_glass) if light_glass else None
        light_sel_panel = _resolve_surface("--selection", light_tokens, light_panel) if light_panel else None

        _check_contrast_pair(label, "light", "--ink on --background", light_ink, light_bg, 4.5, errors)
        _check_contrast_pair(label, "light", "--ink on --surface", light_ink, light_surface, 4.5, errors)
        _check_contrast_pair(label, "light", "--muted on --background", light_muted, light_bg, 4.5, errors)
        _check_contrast_pair(label, "light", "--muted on --panel", light_muted, light_panel, 4.5, errors)
        _check_contrast_pair(label, "light", "--accent on --background", light_accent, light_bg, 4.5, errors)
        _check_contrast_pair(label, "light", "--accent on --surface", light_accent, light_surface, 4.5, errors)
        _check_contrast_pair(label, "light", "--accent on --selection (--glass)", light_accent, light_sel_glass, 4.5, errors)
        _check_contrast_pair(label, "light", "--accent on --selection (--panel)", light_accent, light_sel_panel, 4.5, errors)
        _check_contrast_pair(label, "light", "#ffffff on --accent-fill", white, light_accent_fill, 4.5, errors)
        _check_contrast_pair(label, "light", "--control-border on --surface", light_ctrl_border, light_surface, 3.0, errors)
        _check_contrast_pair(label, "light", "--control-border on --panel", light_ctrl_border, light_panel, 3.0, errors)
        _check_contrast_pair(label, "light", "active .demo-controls border (--accent on --surface)", light_accent, light_surface, 3.0, errors)

        # High-contrast light mode
        hc_light_merged = {**light_tokens, **hc_light_tokens}
        hc_light_panel = _resolve_surface("--panel", hc_light_merged, light_bg)
        hc_light_glass = _resolve_surface("--glass", hc_light_merged, light_bg)
        hc_light_accent = _parse_color("var(--accent)", hc_light_merged)
        hc_light_sel = _resolve_surface("--selection", hc_light_merged, hc_light_glass or hc_light_panel)
        _check_contrast_pair(
            label, "high-contrast-light", "--accent on --selection", hc_light_accent, hc_light_sel, 4.5, errors
        )

    # Dark mode
    dark_merged = {**light_tokens, **dark_tokens}
    dark_bg = _parse_color("var(--background)", dark_merged)
    if dark_tokens and dark_bg is not None:
        dark_surface = _resolve_surface("--surface", dark_merged, dark_bg)
        dark_panel = _resolve_surface("--panel", dark_merged, dark_bg)
        dark_glass = _resolve_surface("--glass", dark_merged, dark_bg)
        dark_ink = _parse_color("var(--ink)", dark_merged)
        dark_muted = _parse_color("var(--muted)", dark_merged)
        dark_accent = _parse_color("var(--accent)", dark_merged)
        dark_ctrl_border = _parse_color("var(--control-border)", dark_merged)
        dark_sel_glass = _resolve_surface("--selection", dark_merged, dark_glass) if dark_glass else None
        dark_sel_panel = _resolve_surface("--selection", dark_merged, dark_panel) if dark_panel else None

        _check_contrast_pair(label, "dark", "--ink on --background", dark_ink, dark_bg, 4.5, errors)
        _check_contrast_pair(label, "dark", "--ink on --surface", dark_ink, dark_surface, 4.5, errors)
        _check_contrast_pair(label, "dark", "--muted on --background", dark_muted, dark_bg, 4.5, errors)
        _check_contrast_pair(label, "dark", "--muted on --panel", dark_muted, dark_panel, 4.5, errors)
        _check_contrast_pair(label, "dark", "--accent on --background", dark_accent, dark_bg, 4.5, errors)
        _check_contrast_pair(label, "dark", "--accent on --surface", dark_accent, dark_surface, 4.5, errors)
        _check_contrast_pair(label, "dark", "--accent on --selection (--glass)", dark_accent, dark_sel_glass, 4.5, errors)
        _check_contrast_pair(label, "dark", "--accent on --selection (--panel)", dark_accent, dark_sel_panel, 4.5, errors)
        _check_contrast_pair(label, "dark", "--control-border on --surface", dark_ctrl_border, dark_surface, 3.0, errors)
        _check_contrast_pair(label, "dark", "--control-border on --panel", dark_ctrl_border, dark_panel, 3.0, errors)
        _check_contrast_pair(label, "dark", "active .demo-controls border (--accent on --surface)", dark_accent, dark_surface, 3.0, errors)

        if hc_dark_tokens:
            hc_dark_merged = {**dark_merged, **hc_light_tokens, **hc_dark_tokens}
            hc_dark_panel = _resolve_surface("--panel", hc_dark_merged, dark_bg)
            hc_dark_accent = _parse_color("var(--accent)", hc_dark_merged)
            hc_dark_sel = _resolve_surface("--selection", hc_dark_merged, hc_dark_panel) if hc_dark_panel else None
            _check_contrast_pair(
                label, "high-contrast-dark", "--accent on --selection", hc_dark_accent, hc_dark_sel, 4.5, errors
            )

    # Print mode
    if not has_print_block:
        errors.append(f"{label}: missing @media print block")
    else:
        required_print_tokens = ("--background", "--ink", "--muted", "--accent")
        missing_print = [tok for tok in required_print_tokens if tok not in print_tokens]
        if missing_print:
            errors.append(
                f"{label}: @media print must explicitly reset light tokens {missing_print}"
            )
        else:
            print_bg = _parse_color("var(--background)", print_tokens)
            print_ink = _parse_color("var(--ink)", print_tokens)
            print_muted = _parse_color("var(--muted)", print_tokens)
            print_accent = _parse_color("var(--accent)", print_tokens)
            _check_contrast_pair(label, "print", "--ink on --background", print_ink, print_bg, 4.5, errors)
            _check_contrast_pair(label, "print", "--ink on #ffffff", print_ink, white, 4.5, errors)
            _check_contrast_pair(label, "print", "--muted on #ffffff", print_muted, white, 4.5, errors)
            _check_contrast_pair(label, "print", "--accent on #ffffff", print_accent, white, 4.5, errors)


def check_styles(errors, site=SITE):
    styles = Path(site) / "styles.css"
    if not styles.is_file():
        errors.append("styles.css: missing website/styles.css")
        return
    check_css_accessibility(styles.read_text(encoding="utf-8"), errors, label="styles.css")


def check_release_metadata(errors, root=ROOT):
    root = Path(root)
    try:
        _manifest, website_data = release_metadata.validate_repository_consistency(root)
    except release_metadata.MetadataError as exc:
        errors.append(f"release-metadata: {exc}")
        return

    index_path = root / "website" / "index.html"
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

    errors.extend(release_metadata.unreleased_tag_reference_errors(root))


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
        for violation in page.aria_violations:
            errors.append(f"{path.name}: {violation}")
        for glyph_err in page.unhidden_glyphs:
            errors.append(f"{path.name}: {glyph_err}")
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
    check_styles(errors)
    check_release_metadata(errors)

    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(
        f"Website: {len(pages)} page(s), {checked} local/repository targets, "
        f"accessibility checks (HTML ARIA, CSS contrast, rem typography, forced-colors, print reset), "
        f"and publishing metadata ({CANONICAL_HOST}) checked; passed"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
