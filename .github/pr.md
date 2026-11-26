# Landing a branch

These rules apply whether a branch lands through a GitHub pull request or a local merge.

- Do the work on a branch off `main`. Agents working in parallel use their own worktree.
- Before landing, bring the branch up to date with `main` and run the verify commands in [`AGENTS.md`](../AGENTS.md) at its tip.
- Merge or push only when the owner says so.

## Pick the merge strategy

- **Several clean commits (the default):** merge with a merge commit, so each commit stays revertible on its own and the branch still reads as one entry. On GitHub, use "Create a merge commit".

  ```bash
  git merge --no-ff <branch>
  ```

  The merge message is a title saying what the branch adds, then one bullet per change:

  ```text
  Improve math and table readability in the transcript

  - Convert \xrightarrow and other math commands that take arguments
  - Cap running text at about 90 characters per line
  - Never break a word across lines in a table column
  ```

- **A single commit:** fast-forward. A merge commit would add nothing.

  ```bash
  git merge --ff-only <branch>
  ```

- **Commits that are noise** ("wip", "fix typo", "try again"): tidy them first by folding fixups into the commits they fix. If the whole branch is really one change, squash it into one commit with a subject and body that follow [`commit.md`](commit.md).

## Reading the history

`git log --first-parent main` shows one entry per landed branch. Plain `git log` shows every commit.
