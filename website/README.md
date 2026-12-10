# MarkDev product website

A standalone static product site: `index.html`, `styles.css`, and `site.js`.
It is separate from MarkDev.app and requires no framework, package install,
external fonts, analytics, or build step.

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
contracts. The site checker also runs through `just check` and `just ci-core`. The checker validates local assets, fragments, semantic landmarks,
unique IDs, and repository documentation destinations. It does not contact
GitHub or claim browser validation.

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
read a visitor's macOS accent or app preferences. The chevron uses the navy and
turquoise palette of `MarkDevLogo.swift`.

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

When a release is published, update the download note alongside the root README
and `docs/releases/README.md`. Confirm the artifact's CPU requirements and
signing status. Do not describe a source version as a downloadable release.

The brand is a text wordmark with a typographic chevron, not a replacement app
icon. Native app/document icon geometry remains owned by `MarkDevLogo.swift`.

## Publishing

The production site is configured for static edge hosting on **Cloudflare Pages**
at `https://markdev.vbcr.dev/` with `website` as the publish directory and no
build step.

### Edge project and DNS isolation

1. Create a dedicated Cloudflare Pages project (default name `markdev`, or set
   the `CLOUDFLARE_PAGES_PROJECT` repository variable) connected to
   `bharathvbcr/MarkDev` with:
   - **Build command**: *(empty — no build step)*
   - **Build output directory**: `website`
2. Bind the custom domain `markdev.vbcr.dev` directly to the dedicated MarkDev
   Cloudflare Pages project.
3. Remove any DNS record, Worker route, or proxy rule that forwards
   `markdev.vbcr.dev` to `bharath.vbcr.dev` so personal portfolio deployments
   cannot overwrite MarkDev routes.
4. Store `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` only in protected
   GitHub Actions repository secrets (never in repository files).

### Preview deployments and production releases

`.github/workflows/website.yml` automates validation, previews, and production
deployment whenever `website/` or the site verification scripts change:

- **Pull requests**: runs `tools/docs/check_site.py` and unit tests, deploys an
  isolated Cloudflare Pages preview URL without affecting `markdev.vbcr.dev`,
  and runs `tools/docs/smoke_test_site.py` against the preview URL.
- **Merges to `main`**: deploys `website/` to production and runs post-deploy
  live verification against `https://markdev.vbcr.dev`.

### Security headers, crawler files, and 404 routing

- `website/_headers` enforces `Strict-Transport-Security`, a strict
  `Content-Security-Policy` (`default-src 'none'; script-src 'self'; style-src 'self'`),
  `X-Content-Type-Options: nosniff`, `Referrer-Policy`, `Permissions-Policy`,
  `X-Frame-Options: DENY`, and explicit `Cache-Control` / `X-Robots-Tag: noindex`
  rules on 404 responses.
- `website/_redirects` canonicalizes `/index.html` to `/` (`301`) and
  deliberately omits any SPA fallback rewrite (`/* /index.html 200`), so unknown
  paths (including `/markdev` and `/waylode`) return HTTP 404 with
  `website/404.html`.
- `website/robots.txt`, `website/sitemap.xml`, and `website/llms.txt` are
  scoped exclusively to `https://markdev.vbcr.dev/` and official
  `bharathvbcr/MarkDev` repository links.

### Live smoke-test procedure

Run the live verification script locally or via the `Website Deploy and Verify`
workflow (`workflow_dispatch`):

```sh
just smoke-test-site
# Or against a preview deployment:
python3 tools/docs/smoke_test_site.py --base-url https://<preview>.markdev.pages.dev
```

The smoke test confirms:

- HTTP 200 on `/`, `/robots.txt`, `/sitemap.xml`, and `/llms.txt` with
  canonical `https://markdev.vbcr.dev/` URLs and zero `bharath.vbcr.dev`
  references.
- HTTP 404 on `/markdev` and `/waylode` serving `website/404.html` with
  explicit `Cache-Control` and security headers.
- Required `Strict-Transport-Security`, `Content-Security-Policy`, and
  `X-Content-Type-Options: nosniff` headers on responses.

### Rollback

- **Immediate edge rollback**: in the Cloudflare Pages dashboard for the
  `markdev` project, select the last known-good production deployment and
  choose **Rollback to this deployment**, then re-run `just smoke-test-site`.
- **Source rollback**: revert the offending commit on `main`; pushing the revert
  triggers `.github/workflows/website.yml` to redeploy `website/` and re-verify
  the live routes.

