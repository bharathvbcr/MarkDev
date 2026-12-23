# Release history

[Documentation](../README.md) / Releases

App version, build number, and published release metadata are owned by [`release-manifest.json`](../../release-manifest.json) and synchronized with [`project.yml`](../../project.yml) and [`core/Cargo.toml`](../../core/Cargo.toml). A release-note file or Git tag is not proof that a downloadable artifact has been published.

| Version | Status | Notes |
| --- | --- | --- |
| [v1.2.0](v1.2.0.md) | Prepared; not published yet | Universal (Apple silicon and Intel), macOS 15+ (build 12) |
| [v0.0.5](v0.0.5.md) | Latest published GitHub release | Universal (Apple silicon and Intel), macOS 15+, ad-hoc signed and not notarized (build 11) |
| [v0.0.4](v0.0.4.md) | Source milestone; no published GitHub release found | Native HTML, document links, I/O and accessibility work |
| [v0.0.3](v0.0.3.md) | Published GitHub release | Apple silicon, macOS 26+, ad-hoc signed and not notarized |

Use [GitHub Releases](https://github.com/bharathvbcr/MarkDev/releases) for the current artifact list and attached checksums. Newer source has universal Release build settings and a macOS 15.0 deployment target; neither changes the architecture, minimum macOS, or signing of previously published artifacts.

For maintainers: [release process](../releasing.md).
