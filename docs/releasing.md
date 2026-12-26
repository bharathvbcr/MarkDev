# Releasing MarkDev

[Documentation](README.md) / Release process

The canonical [`release-manifest.json`](../release-manifest.json), [justfile](../justfile), [release prep helper](../tools/release/release_prep.py), [release helper](../tools/release/release.py), [release-prep workflow](../.github/workflows/release-prep.yml), and [release workflow](../.github/workflows/release.yml) own this process. Use the automated Release PR pipeline or these commands rather than manually assembling an archive. [`.github/workflows/website.yml`](../.github/workflows/website.yml) checks the product website but does not publish it; see [website maintenance](../website/README.md).

## Automated Release PR pipeline

1. **Release PR, started by hand (`.github/workflows/release-prep.yml`)**: Run the **Release Prep** workflow from the Actions tab, or with `gh workflow run release-prep.yml`. It needs the `RELEASE_APP_ID` and `RELEASE_APP_PRIVATE_KEY` secrets and fails at its first step without them. `tools/release/release_prep.py prepare` then computes the next semantic version and monotonic build number, updates `release-manifest.json`, `project.yml`, `core/Cargo.toml`, `core/Cargo.lock`, `docs/releases/vX.Y.Z.md`, `docs/releases/README.md`, `website/release.json`, and `website/index.html`, and opens or updates a Release PR on branch `release/next`.
2. **Annotated tag on Release PR merge**: Merging the Release PR triggers the isolated `tag-release` job, which validates repository metadata consistency and pushes an annotated `vX.Y.Z` tag using a scoped GitHub App token (`RELEASE_APP_ID` / `RELEASE_APP_PRIVATE_KEY` secrets) so `.github/workflows/release.yml` triggers automatically.
3. **Build, verify, publish, and sync website (`.github/workflows/release.yml`)**:
   - `preflight`, `checks`, and `stage` run with read-only `contents: read` permissions (no write credentials on build or test jobs), verify the pinned toolchain (`just verify-release-toolchain`), build the universal (`arm64` + `x86_64`) archive, and verify all bundles and checksums.
   - `publish` downloads the verified staged artifact, attaches assets to the draft release (`just release-draft`), and publishes it as Latest on GitHub Releases (`just release-publish`).
   - `sync-website` commits the published release metadata back to `main` (`release-manifest.json`, `website/release.json`, `website/index.html`, `docs/releases/README.md`), which starts the checks in `.github/workflows/website.yml`. Nothing in this repository deploys the updated website.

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

## Signing, notarization, and distribution channels

The default Release recipe (`just build-release`) uses ad-hoc signing. The `notarize` job in `.github/workflows/release.yml` adds Developer ID signed, notarized assets; it runs only when the repository variable `ENABLE_NOTARIZED_CHANNELS` is `true` and the protected `release-distribution` GitHub Environment holds the signing and notarization secrets, and no release has been published through it yet. It holds read-only repository credentials and hands its output to `publish` as an artifact; `publish` runs when `notarize` succeeded or was skipped, and never after it failed. The job runs:

1. **Developer ID signing & hardened runtime**: `just build-release-signed "$APPLE_SIGNING_IDENTITY"` using the base64-encoded `.p12` certificate (`APPLE_DEVELOPER_ID_CERT_P12`) imported into an ephemeral keychain that is deleted in an `if: always()` cleanup step.
2. **Universal DMG packaging & Apple notarization**: `just release-dmg vX.Y.Z "$APPLE_SIGNING_IDENTITY"` and `just release-notarize vX.Y.Z` (submitting via `xcrun notarytool submit --wait` with App Store Connect API credentials `APPLE_NOTARY_KEY_P8` / `APPLE_NOTARY_KEY_ID` / `APPLE_NOTARY_ISSUER_ID`, stapling with `xcrun stapler staple`, and verifying Gatekeeper via `spctl --assess`).
3. **Homebrew Cask & `markdev` CLI**: `just release-cask vX.Y.Z` renders and validates `markdev.rb` (`depends_on macos: ">= :sequoia"`, universal DMG SHA-256, and `binary "#{appdir}/MarkDev.app/Contents/Resources/markdev"`). The cask is attached to the release; publishing it to a tap is a separate step.

The app links no updater, so a release carries no update feed.

`just install` and `just install-signed` use the atomic installer and require the exact installed Quick Look extension registration.

Keep these outcomes separate in the release report: build/test success, signature validation, archive verification, notarization/stapling, installation, Gatekeeper acceptance, and physical Finder preview. A check that could not run is unverified.
