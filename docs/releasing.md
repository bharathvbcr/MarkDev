# Releasing MarkDev

[Documentation](README.md) / Release process

The [justfile](../justfile), [release helper](../tools/release/release.py), and [release workflow](../.github/workflows/release.yml) own this process. Use their commands rather than manually assembling an archive. Publishing a website is separate; see [website maintenance](../website/README.md).

## Prepare a coherent source revision

1. Update `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml` and the matching release notes. Distinguish shipped changes from source-only work.
2. Regenerate inputs through `just generate`. Review the source and lockfile changes, then commit the intended release revision.
3. Run `just ci-local` on that revision. It verifies the pinned toolchain, release contracts, core configurations and performance, Swift tests, and universal Release build. Record actual results and any external validation still required.
4. Create the matching annotated version tag on the tested commit. Do not tag unrelated dirty work.

## Stage and verify

With the intended tag, run the canonical sequence (replace `vX.Y.Z` with the actual version):

```sh
just release-preflight vX.Y.Z
just build-release
just release-stage vX.Y.Z
just release-verify vX.Y.Z
```

Staging requires a clean checkout and checks source/tag identity, owned bundles, architectures, versions, extracted content, and checksums. Release output includes the zip, SHA-256 checksum, and source manifest.

## Upload, inspect, then publish

Push the intended branch and tag only after local validation and staging. The tag workflow repeats its gates and uploads a **draft**; it does not publish automatically. Inspect the workflow result and downloaded artifacts before publishing the draft.

`just release-draft vX.Y.Z` can resume missing uploads with the pinned GitHub CLI. It refuses observed published releases and mismatched existing assets. Do not publish concurrently with a retry: GitHub does not provide a transaction spanning the draft-state check and later upload/edit.

After publication, verify the public artifact list and update the [release index](releases/README.md), README, and website download status. Confirm CPU requirements from the actual archive rather than from current build settings.

## Signing, notarization, and distribution channels

The default Release recipe (`just build-release`) uses ad-hoc signing for local verification. For public distribution on **macOS 15.0+**, the protected `notarize-and-publish-channels` job in `.github/workflows/release.yml` (scoped to the `release-distribution` GitHub Environment) automates:

1. **Developer ID signing & hardened runtime**: `just build-release-signed "$APPLE_SIGNING_IDENTITY"` using the base64-encoded `.p12` certificate (`APPLE_DEVELOPER_ID_CERT_P12`) imported into an ephemeral keychain that is deleted in an `if: always()` cleanup step.
2. **Universal DMG packaging & Apple notarization**: `just release-dmg vX.Y.Z "$APPLE_SIGNING_IDENTITY"` and `just release-notarize vX.Y.Z` (submitting via `xcrun notarytool submit --wait` with App Store Connect API credentials `APPLE_NOTARY_KEY_P8` / `APPLE_NOTARY_KEY_ID` / `APPLE_NOTARY_ISSUER_ID`, stapling with `xcrun stapler staple`, and verifying Gatekeeper via `spctl --assess`).
3. **Homebrew Cask & `markdev` CLI**: `just release-cask vX.Y.Z` renders and validates `markdev.rb` (`depends_on macos: ">= :sequoia"`, universal DMG SHA-256, and `binary "#{appdir}/MarkDev.app/Contents/Resources/markdev"`).
4. **Sparkle 2 auto-updates**: `just release-appcast vX.Y.Z` generates and validates `appcast.xml` (`sparkle:minimumSystemVersion` `15.0`) signed with the protected `SPARKLE_PRIVATE_ED_KEY` EdDSA key.

`just install` and `just install-signed` use the atomic installer and require the exact installed Quick Look extension registration.

Keep these outcomes separate in the release report: build/test success, signature validation, archive verification, notarization/stapling, installation, Gatekeeper acceptance, and physical Finder preview. A check that could not run is unverified.
