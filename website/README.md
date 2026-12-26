# MarkDev product website

A standalone static product site: `index.html`, `404.html`, `styles.css`,
`site.js`, `favicon.svg`, and host / discovery metadata (`CNAME`,
`robots.txt`, `sitemap.xml`, `llms.txt`). It is separate from MarkDev.app and
requires no framework, package install, external fonts, analytics, or build step.

## Preview and verify

From the repository root:

```sh
just website
```

Open [the local preview](http://127.0.0.1:8000). Stop the server with Control-C.
The server binds only to loopback and serves only `website/`. If port 8000 is
busy, supply another port, or use `just website 0` and open the available address
printed by the server.

```sh
just check-docs
```

This runs the Python static site checker and existing Rust documentation
contracts. The site checker also runs through `just check`, `just ci-core`, and
the website workflow. The checker validates local assets,
fragments, semantic landmarks, unique IDs, repository documentation
destinations, and canonical host consistency across `CNAME`, `robots.txt`,
`sitemap.xml`, `llms.txt`, `404.html`, and HTML canonical/Open Graph metadata.
It does not contact GitHub or claim browser validation.

For browser review, inspect desktop and narrow/mobile widths; ensure no
horizontal page overflow, switch the Preview/Source example with pointer and
keyboard, follow the page navigation, and repeat with JavaScript disabled and
reduced motion enabled. The site remains readable without JavaScript.

## Page content

The product page includes a workspace illustration, feature overview, detailed
writing and vault sections, workspace tools and shortcuts, optional assistance,
first-use steps, documentation links, FAQ, and release information. The page
index links directly to the longer sections.

Technical-note source and FAQ answers use native `details`/`summary` disclosures;
they work with keyboard input and without JavaScript. Examples are illustrative
content, not screenshots or live application state. When editing them, keep
source examples consistent with their presented content.

## App theme

The site follows MarkDev's default Standard font preset and System appearance.
CSS tokens adapt the system typography and semantic colors from
[`EditorTheme.swift`](../app/MarkDevKit/Editor/EditorTheme.swift), using opaque
writing surfaces and adaptive light/dark colors. Radius values (8/12/18) and
motion durations (220/340 ms) come from
[`GlassTheme.swift`](../app/MarkDevKit/Design/GlassTheme.swift). Browser colors
and easing approximate the native semantic colors and springs; they do not
read a visitor's macOS accent or app preferences. The header mark and favicon
use the midnight, mint-cyan, and sky-cobalt Folded `M↓` geometry emitted from
`MarkDevLogo.swift`.

Glass is confined to navigation chrome. Reduced motion, increased contrast,
and reduced transparency preferences have CSS fallbacks. Review both system
color schemes when changing the website.

## Content ownership

The workspace is explicitly labeled an illustration, not an application
screenshot. Its Preview/Source buttons switch one curated note example, not a
browser implementation of the native editor. The decorative sidebar, outline,
and terminal do not impersonate working app controls.

The guide links point to canonical Markdown files on GitHub, avoiding a second
copy of the documentation. New guide destinations become publicly available
when the corresponding repository changes are published. Review link targets
against the final branch before publishing this site.

When a release is published, `.github/workflows/release.yml` updates `release-manifest.json`, `website/release.json`, `website/index.html`, and `docs/releases/README.md`. In the website workflow (`.github/workflows/website.yml`), `python3 tools/release/release_metadata.py render-site` bakes `website/release.json` directly into `website/index.html` before `tools/docs/check_site.py` runs, keeping the download notes functional without JavaScript. Do not describe a source version as a downloadable release.

The header pairs the Folded `M↓` mark (`favicon.svg`, generated via `just brand`)
with the MarkDev wordmark. Native app, document, and standalone brand geometry
remains owned by `MarkDevLogo.swift`.

## Publishing

This repository checks the site but does not publish it. On every push to `main`
(and on manual `workflow_dispatch`),
[`.github/workflows/website.yml`](../.github/workflows/website.yml) runs the
static site checker, the accessibility tests, and the live verifier's own tests.

<https://markdev.vbcr.dev/> is served by Firebase Hosting from outside this
repository, so a change to `website/` does not reach that address by itself.
GitHub Pages is not enabled. `website/CNAME` records the canonical host, which
`check_site.py` compares with the other metadata files.

Preserve relative asset paths in `index.html` (`styles.css`, `site.js`) so
`just website` local preview continues to work unchanged. Publish linked
repository documentation before or alongside site updates.

### Live site verification

`tools/docs/verify_live_site.py` checks whether the live domain serves the
contents of `website/`. It is run by hand, and it fails while the domain serves
a different build of the site:

```sh
python3 tools/docs/verify_live_site.py --retries 1
```

```sh
curl -fsSI https://markdev.vbcr.dev/
curl -fsS https://markdev.vbcr.dev/robots.txt
curl -fsS https://markdev.vbcr.dev/sitemap.xml
curl -fsS https://markdev.vbcr.dev/llms.txt
curl -i http://markdev.vbcr.dev/
curl -i https://markdev.vbcr.dev/markdev
```

When the domain serves `website/`:

- `https://markdev.vbcr.dev/` returns HTTP 200 with the static MarkDev page.
- `/robots.txt`, `/sitemap.xml`, and `/llms.txt` return HTTP 200 and reference
  only `markdev.vbcr.dev` and official MarkDev repository links.
- `http://markdev.vbcr.dev/` redirects to `https://markdev.vbcr.dev/`.
- Unmapped paths (such as `/markdev` or `/waylode`) return HTTP 404 with the
  MarkDev `404.html` page.
