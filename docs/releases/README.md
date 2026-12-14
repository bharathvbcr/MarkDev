# Release history

[Documentation](../README.md) / Releases

App version and build number are owned by [`project.yml`](../../project.yml). A release-note file or Git tag is not proof that a downloadable artifact has been published.

| Version | Status | Notes |
| --- | --- | --- |
| [v0.0.5](v0.0.5.md) | Current source: build 11 on `main`, past tag `v0.0.5`; no published GitHub release found (latest published artifact remains v0.0.3) | macOS 15.0+ (Sequoia and macOS 26+) universal (`arm64` + `x86_64`) support, notarized DMG / Homebrew Cask / `markdev` CLI / Sparkle auto-update pipeline |
| [v0.0.4](v0.0.4.md) | Source milestone; no published GitHub release found | Native HTML, document links, I/O and accessibility work |
| [v0.0.3](v0.0.3.md) | Latest published GitHub release | Apple silicon, macOS 26+, ad-hoc signed and not notarized |

Use [GitHub Releases](https://github.com/bharathvbcr/MarkDev/releases) for the current artifact list and attached checksums. Newer releases target **macOS 15.0 (Sequoia) or later** as universal (`arm64` + `x86_64`) builds and support Developer ID signed, Apple-notarized DMG downloads, Homebrew Cask (`markdev`), the bundled `markdev` CLI launcher, and Sparkle 2 `appcast.xml` auto-updates; that does not retroactively change the architecture or signing of previously published v0.0.3 artifacts.

For maintainers: [release process](../releasing.md).
