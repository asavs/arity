# AGENTS.md

Standing instructions for coding agents (`arity`, `pi`, Claude Code, Codex, Cursor) working in this repository. Explore the code to learn its layout; this file holds only what reading the code will not tell you.

## Hard Invariants (Never Violate)

1. **`entries` is the sole durable history.** New durable state is a new `EntryKind`. Every projection table (`threads`, `deliveries`, and future `items`/`edges`) is updated inside `Store::apply_entry_to_projections`, rebuilt by `Store::rebuild_projections()` and checked by `arity replay-check`. Add a replay-parity test with every new projection.
2. **Single writer.** Never execute model turns, network streaming, or workspace tools inside `core/src/ffi.rs`, SwiftUI, or non-worker CLI commands. Frontends only append idempotent intent entries (`request_id TEXT UNIQUE`, checked before any side effect such as `git apply`) and spawn or signal `arity worker` (`Contents/MacOS/arity-worker` in the app bundle).
3. **Truncation & crash safety.** Never execute tool calls unless a complete `model.completed` entry is committed first. Never auto-rerun a mutating `tool.call` lacking a `tool.result` receipt on recovery; restore `last_tree_sha`, record `status = "unknown"`, and halt the turn.
4. **Additive schema & zero sidecars.** Schema changes on `arity.db` must be strictly additive (`CREATE TABLE IF NOT EXISTS` / guarded migrations). Never introduce unlocked JSON state sidecar files beside `arity.db` (`0600` `keys.json` and `codex-auth.json` are the sole exceptions).
5. **Isolated test state.** Never touch the user's live `~/Library/Application Support/Arity` during automated tests or QA runs. Always set `ARITY_HOME="$(mktemp -d)"`.

## Verify Commands

Run these before finishing any code change:

```bash
cargo clippy --all-targets -- -D warnings
cargo test
./app/build.sh --no-open
```

When driving `Arity.app` for UI verification on macOS, always target the app in the background (`scope: "app"` / `cua-driver`) against a temporary `ARITY_HOME`; never steal foreground focus or move the user's cursor.

## Read Before You…

- **Commit:** [`.github/commit.md`](.github/commit.md)
- **Land a branch:** [`.github/pr.md`](.github/pr.md)
- **Tag or release:** [`.github/release.md`](.github/release.md)
- **Edit `.wiki/`:** [`.wiki/CONTRIBUTING.md`](.wiki/CONTRIBUTING.md)
- **Set up, build or package:** [`CONTRIBUTING.md`](CONTRIBUTING.md)
