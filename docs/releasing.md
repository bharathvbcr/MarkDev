# Releasing MarkDev

[Documentation](README.md) / Release process

The canonical [`release-manifest.json`](../release-manifest.json), [justfile](../justfile), [release prep helper](../tools/release/release_prep.py), [release helper](../tools/release/release.py), [release-prep workflow](../.github/workflows/release-prep.yml), and [release workflow](../.github/workflows/release.yml) own this process. Use the automated Release PR pipeline or these commands rather than manually assembling an archive. Publishing the product website is handled by [`.github/workflows/pages.yml`](../.github/workflows/pages.yml); see [website maintenance](../website/README.md).

## Automated Release PR pipeline

1. **Automatic Release PR on `main` pushes (`.github/workflows/release-prep.yml`)**: When commits land on `main`, `tools/release/release_prep.py prepare` computes the next semantic version and monotonic build number, updates `release-manifest.json`, `project.yml`, `core/Cargo.toml`, `core/Cargo.lock`, `docs/releases/vX.Y.Z.md`, `docs/releases/README.md`, `website/release.json`, and `website/index.html`, and opens or updates a Release PR on branch `release/next`.
2. **Annotated tag on Release PR merge**: Merging the Release PR triggers the isolated `tag-release` job, which validates repository metadata consistency and pushes an annotated `vX.Y.Z` tag using a scoped GitHub App token (`RELEASE_APP_ID` / `RELEASE_APP_PRIVATE_KEY` secrets) so `.github/workflows/release.yml` triggers automatically.
3. **Build, verify, publish, and sync website (`.github/workflows/release.yml`)**:
   - `preflight`, `checks`, and `stage` run with read-only `contents: read` permissions (no write credentials on build or test jobs), verify the pinned toolchain (`just verify-release-toolchain`), build the universal (`arm64` + `x86_64`) archive, and verify all bundles and checksums.
   - `publish` downloads the verified staged artifact, attaches assets to the draft release (`just release-draft`), and publishes it as Latest on GitHub Releases (`just release-publish`).
   - `sync-website` commits the published release metadata back to `main` (`release-manifest.json`, `website/release.json`, `website/index.html`, `docs/releases/README.md`), triggering `.github/workflows/pages.yml` to deploy the updated static website.

## Local stage and verify

With an annotated tag on a clean checkout, you can still run the canonical verification sequence locally (replace `vX.Y.Z` with the actual version):

```sh
just release-preflight vX.Y.Z
just build-release
just release-stage vX.Y.Z
just release-verify vX.Y.Z
```

Staging requires a clean checkout and checks source/tag identity, owned bundles, architectures, versions, extracted content, and checksums. Release output includes the zip, SHA-256 checksum, and source manifest.

`just release-draft vX.Y.Z` and `just release-publish vX.Y.Z` use the pinned GitHub CLI (`verify-github-cli`), refuse observed published releases during draft upload, and verify every remote asset digest before publishing.

## Signing and installation

The default Release recipe uses ad-hoc signing. `just build-release-signed` selects an exact identity and enables hardened runtime; neither path alone provides notarization. `just install` and `just install-signed` use the atomic installer and require the exact installed Quick Look extension registration.

Keep these outcomes separate in the release report: build/test success, signature validation, archive verification, installation, Gatekeeper acceptance, and physical Finder preview. A check that could not run is unverified.
