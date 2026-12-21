# Git Hooks, Merge-History Semantics, and Archaeology

**When to read:** Before installing or troubleshooting git hooks (`dp hooks install`, `DEV_PROC_STRICT`), or when inspecting unit or repo history (`dp log`, `dp log --since-state`, `dp dig`, `dp report`).

## Git hooks (`dp hooks install`)

```sh
dp hooks install
DEV_PROC_STRICT=1 git commit …
```

`dp hooks install` adds `pre-commit` (`check --staged --hook`) and `commit-msg` (`check-msg`) checks. Both warn by default; `DEV_PROC_STRICT=1` makes them block.

- **`pre-commit` (`check --staged`):** lints every team work dir without requiring `STATE.md` edits on code commits.
- **`commit-msg` (`check-msg`):**
  - flags missing or malformed `Work:` trailers;
  - warns when a worktree is bound to an active unit and no `Work:` trailer names that unit or a descendant of it (multi-unit commits naming the bound unit or a descendant stay valid);
  - flags each `Work:` line that `git interpret-trailers --parse` does not return;
  - reads the comment prefix from git's own template lines in the message file, falls back to `core.commentString` / `core.commentChar`, and skips the parser check when the prefix is `auto` and no template shows it; a custom `trailer.separators` is not handled.

## Per-unit commit history (`dp log`)

```sh
dp log <unit> [--since <date>] [--limit <n>] [--json]
```

Per-unit commit history lives in git. `dp log` lists direct commits advancing one unit reachable from `HEAD`, newest first, combining:

1. commits carrying a `Work: <id>` trailer; and
2. commits touching the unit's folder (across rescopes and merged branches).

On the path pass, merge commits count when a unit file differs from every parent under git's combined diff (such as conflict resolutions or two-sided same-file merges), while one-sided merges do not. Both passes are deduplicated before `--limit` is applied. Active units accept a label or `U-…` id; closed units require their `U-…` id. On a work dir with no git history, `log` prints a clean message (`[]` with `--json`) and exits 0.

## State lag audit (`dp log --since-state`)

```sh
dp log <unit> --since-state [--limit <n>] [--json]
```

To check whether a unit's living state lags behind its code commits, run the opt-in advisory audit `dp log <unit> --since-state`. It reports `Work: <id>` commits (with their dates) since the unit's `STATE.md` last changed, treats `no-history` and `incomplete-history` (shallow/grafted history or history read budget exceeded) as explicit outcomes of their own, stays within the 64 MiB read budget, and always exits 0 on advisory outcomes (`status` and `check` stay free of history reads).

## Digging deleted and superseded records (`dp dig`)

```sh
dp dig <U-… | D-… | L-… | B-… | O-…>
```

Deleted documents stay in git history. `dp dig` lists commits carrying that id's trailer and prints the last version of the deleted files, plus what the root's `closed/` holds for it. A superseded decision is found the same way, through the `supersedes:` field and the `Supersedes:` trailer.

## History overview (`dp report`)

```sh
dp report [<range>] [--since <date>]
```

For an overview of a stretch of history, `dp report` lists the units delivered, scrapped and still open, with their commit counts and parents, and the records added and removed. The default range is the last tag to `HEAD`. It reads only git, so uncommitted work is left out.
