# Trust Model, Filesystem Limits, and Read Budgets

**When to read:** Before diagnosing or handling symlink refusals, non-regular-file errors, oversized-document warnings, directory or git read budget failures, ref symbol boundary errors, or untrusted-checkout problems reported by `dp check` or `dp status`.

## Untrusted checkouts threat model

A work dir arrives with whatever a checkout commits, so dev-proc never lets the checkout choose what it reads or where it writes. All limits below are fixed in the script, not user settings, and every violation shows as a problem on its unit, record or root in `check`, `status` and `status --json`.

## Filesystem limits and read budgets

- **Symlinks:** a document or directory that is a symlink is never followed, and nothing is created through one.
- **File types and per-document cap:** a document over **1 MiB** or one that is not a regular file (fifo, device) is not read.
- **Shared document read budget:** all documents read by one command share a **64 MiB** budget.
- **Directory entry budget:** all directory entries listed by one command share a **50,000**-entry budget; past it, folders not yet listed are reported, not read.

## Bounded git reads

What `report`, `dig` and `log` read from git history is bounded the same way:

- A committed document over **1 MiB** is not read (`report` shows that unit's parent as unknown with the reason, and `dig` prints a note for it).
- What `report`, `dig` and `log` read from git counts against the **64 MiB** budget, so a `log` past it fails the command instead of being cut short (except the advisory `log --since-state` audit, which reports `incomplete-history` as described in [hooks-and-archaeology.md](hooks-and-archaeology.md)).
- Every other git read is capped at **64 MiB** on its own and fails past it.

## Ref symbol lookup boundary

A ref's `#symbol` is looked up only in a regular, small file whose real path is inside the repo the ref resolves in, and is neither git-ignored nor in that repo's git dir.

## Work dir discovery vs named roots

- A team work dir found by searching (a `.work` or a `.dev-proc.toml` `work_dir`) that is itself a symlink, or leads outside the repo, is refused, and so is a `work_dir` of `.git`; a plain git-ignored one is fine.
- Outside a git repo there is no repo to keep a work dir inside, so that containment check is skipped there.
- A root you name yourself (`--root`, `DEV_PROC_ROOT`, `dev-proc.root`) is your choice and stays exempt from the search-containment check.
- Naming is the trust boundary for saves: committing runs the target repo's hooks and config, which a checkout must not choose. A committed `save = true` decides only whether a root you named in that repo is committed, never which root or which repo, and is never read for the repo you run in (see [roots-and-saving.md](roots-and-saving.md) for save mechanics).
