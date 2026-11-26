# Releases

- Use a bare SemVer tag without a `v` prefix: `0.0.1`, `0.0.2`, `0.1.0`.
- Omit the version number from the release title and headings.
- Tag as the owner's `asavs` Git identity.

## Release gates

Before cutting a release tag:

1. Bump versions in `core/Cargo.toml`, `cli/Cargo.toml`, and `app/Info.plist` (`CFBundleShortVersionString` + `CFBundleVersion`).
2. Run **Gate 1 (CLI Gate):** the verify commands in [`AGENTS.md`](../AGENTS.md), plus an end-to-end CLI smoke run against an isolated `ARITY_HOME` that ends with `arity replay-check` reporting `ok: true`.
3. Run **Gate 2 (App Gate):** launch the built `Arity.app` against an isolated `ARITY_HOME` and verify the core UI flows with background app-scoped computer use, without disturbing foreground focus.
4. Build the distributable image with `./app/package.sh`.
5. Create an annotated tag:

   ```bash
   git tag -a 0.0.1 -m "Arity 0.0.1"
   ```
