# Commits

- Make each commit one self-contained change that builds and passes the verify commands in [`AGENTS.md`](../AGENTS.md) on its own.
- Write the subject in the imperative and in sentence case, with no trailing period, saying what changes: `Render assistant messages as block-level Markdown`. Aim for under about 72 characters.
- Add a body when the reason for the change is not obvious from the diff. Wrap it at about 72 characters.
- Commit as the owner's `asavs` Git identity. Leave out agent co-author trailers and tool signatures.
- Never commit secrets: `keys.json`, `codex-auth.json`, `.env` files or tokens.
- Rewriting commits that have not been pushed (amend, reorder, fold fixups into the commit they fix) is fine. Never rewrite pushed history on `main`.

When a branch is ready to land, follow [`pr.md`](pr.md).
