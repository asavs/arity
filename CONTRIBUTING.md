# Contributing to Arity

Arity is developed in small, SemVer-tagged increments (see the [roadmap](README.md#roadmap)). Every change must keep both the `arity` CLI and `Arity.app` working over the same SQLite spine, and must keep the hard invariants in [`AGENTS.md`](AGENTS.md).

## Prerequisites

- **macOS 14+** (macOS 26+ SDK recommended for SwiftUI Liquid Glass work in `0.0.5`+)
- **Rust** (`edition = "2024"`, `cargo`, `clippy`)
- **Xcode / Swift toolchain** (`xcodebuild`, `xcrun actool`, `swift build`, `hdiutil`)

## Building and testing

Before finishing any change, run the verify commands in [`AGENTS.md`](AGENTS.md).

To try the CLI by hand without touching your own `~/Library/Application Support/Arity` data:

```bash
export ARITY_HOME="$(mktemp -d)"
cargo run -p arity-cli -- status
cargo run -p arity-cli -- replay-check
```

To build the Mac app:

```bash
./app/build.sh --no-open   # debug build without stealing focus
./app/build.sh             # debug build and launch
./app/package.sh           # release build + DMG in app/build/
```

## Git workflow

- [Commits](.github/commit.md): one self-contained change per commit, message style, and identity.
- [Landing a branch](.github/pr.md): when to use a merge commit, a fast-forward or a squash.
- [Releases](.github/release.md): tag naming and release gates.

## Design wiki

Before editing anything under `.wiki/`, read [`.wiki/CONTRIBUTING.md`](.wiki/CONTRIBUTING.md).
