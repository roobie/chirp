# Roots, Configuration, Saving, and Refused Repositories

**When to read:** Before configuring or working in an out-of-band root, a renamed `.dev-proc.toml` work dir, a cross-repo `repo:path#symbol` ref, a pinned `DEV_PROC_ROOT`, a root outside git or with no history, saved-root commits or locks, closing an out-of-band/no-history unit, or recovering from a repository that git refuses.

## Where the work dir is

A repo may have several work dirs (e.g. one per project in a monorepo), so a command that works on one root takes the first of these that is set:

1. `--root`, whose default is `DEV_PROC_ROOT`;
2. `git config dev-proc.root` (in a git repo only);
3. the nearest work dir from the current directory up to the repo top, which in a linked worktree is that worktree's top, so its own copy. Outside a git repo, up to `/`.

A named root (1 or 2) that does not exist, and finding none, fail as described under exit codes in [schemas-and-records.md](schemas-and-records.md). `init` creates its `dir` argument's work dir, else the first of 1 and 2 that is set, else one in the current directory. In a repo, `find` and `check` instead cover every work dir git tracks or would track anywhere in it, plus `dev-proc.root`, and not `--root`. Outside a repo they cover the one root.

## Work dir name (`.dev-proc.toml`)

A directory can rename its work dir for everyone with a committed `.dev-proc.toml` holding `work_dir = ".tasks"`. The setting covers that directory only, not the ones below it. Without the file the name is `.work`; wherever this skill says `.work/`, read that directory's name; the lookup above asks each directory for its own. `check` warns about a `.work` left beside the renamed dir. A git-ignored `.dev-proc.toml` is skipped, with a warning. Its other key, `save = true`, offers that work dir to dev-proc's saves (see Saving an out-of-band root below); it must be a boolean.

## Out-of-band roots

For work of your own that the team should never see, set `git config dev-proc.root <path>`. The path can have any name and sit anywhere: relative to the repo top, absolute, or `~/…`. It is clone-local (or global) git config, so it never lands in the repo. Its place in the lookup is above. Its refs resolve against the repo the command runs in, unless they name theirs (next section). The commit hooks and `trailers` never ask for it or name it, and `close` and `record --supersedes` print no trailer for it, so its ids stay out of team commits. Keep it outside the repo or git-ignored (`.git/info/exclude`); `check` warns otherwise. Team-root commit rules never apply to it; what an out-of-band root gets is in Saving an out-of-band root below. `dig` and `log` search that repo.

## Refs that name their repo

One root can serve several repos (each sets `dev-proc.root` to it), and a plain ref resolves only in the repo the command runs in, so a ref into another repo is written `<repo>:<path>[#symbol]`. The name maps to a checkout's top in the person's own git config:

```sh
git config --global dev-proc-repo.<repo>.path <checkout>
```

The path is absolute or `~/…`, and is never read from a work dir, so a checkout cannot choose where dev-proc reads. A ref naming the repo the command runs in resolves in the current checkout, a worktree included, so uncommitted work counts as it does for a plain ref. A name nobody mapped, or a mapping that is not a checkout's top, is a problem on the record in `check`.

## Pinned options

An option that holds for every command takes its default from a `DEV_PROC_<NAME>` environment variable; the command line still wins. Today that is `DEV_PROC_ROOT` for `--root`, an absolute path. Set it per directory with direnv (`export DEV_PROC_ROOT=$PWD/.mine` in an `.envrc`) and every command run there, `init` included, uses that work dir, in or out of a git repo. It is an alias for `--root`, not a second `dev-proc.root`, so `find` and `check` do not cover it.

## Outside a git repo

dev-proc also runs in a directory that is in no git repo. `dev-proc.root` is not read there. Refs resolve against the work dir's parent. `trailers`, `check-msg`, `check --staged`, `hooks` and `report` need git and say so. Such a work dir has no history (next section).

## No history

A work dir in no git repo, or git-ignored in the one it sits in, has no history to keep what `close` and `record --supersedes` remove. There they move the files to the work dir's `closed/` instead of deleting them, and `dig` reads them from there, and also where the root has history now, for what it kept before. `status`, `find` and `check` never look in `closed/`.

## A repo git refuses

When git refuses the current checkout, discovery stays inside it. Changes require an explicit `--root` or `DEV_PROC_ROOT`, since git cannot supply your private `dev-proc.root`. Omit the directory argument to `init` in that case. A repo that is there but that git fails on (dubious ownership, a broken `.git`) is not "no history": taking it for that would split a root's archive by which user closed the unit. `close`, `drop`, `record --supersedes`, `apply`, `dig` and `log` fail before changing anything, with git's reason and, for ownership, the exact `git config --global --add safe.directory <top>` to run. `status` and `check` still work and list it as a problem of the root.

## Deletion safety (HEAD vs disk)

Where a root has history — whether a team root or an out-of-band one in a repo of its own — the deletion commands listed in [SKILL.md](../SKILL.md) check what they would delete by comparing the disk with HEAD itself, not through the index. A file counts as held when a commit of it would store what HEAD holds (eol attributes and clean filters apply): untracked files, edited files (whatever the index flags say), ignored files, and a nested repo or other odd entry alike are refused and named. Commit first; an ignored file needs `git add -f`, or the work dir must stop being ignored.

## Saving an out-of-band root

`status` marks such a root `(out-of-band)`. An out-of-band commit has no code to tie to, so it is only a save point that `close` and `dig` rely on; an agent that forgets it loses history, so where dev-proc can commit, it does, and the team-root commit rules (docs in the code commit, `Work:` trailers on code commits) do not apply.

### Saved by dev-proc

A root you named (`--root`, `DEV_PROC_ROOT`, `dev-proc.root`) is saved by dev-proc when its real path is the top of a git repo of its own, or is the work dir of a directory whose `.dev-proc.toml`, committed in that repo, sets `save = true`, provided that repo is not the one you run in (see [trust-and-limits.md](trust-and-limits.md) for why naming is the trust boundary and why the repo you work in never opts in). A larger repo's commits belong to whoever reads that repo, so only the repo itself can offer one of its work dirs for saves; the repo you work in carries code and docs together. The offer binds to the real path and to what HEAD holds: the file must be a regular file in HEAD beside the root, its `save` and `work_dir` (default `.work`, which must be the root's name) are read from that commit, and an edit of the working copy changes nothing until it is committed. The repo you work in is judged by repo, so a linked worktree of it never offers either. The commit holds only the root's own paths.

- Each command that changes the root is one commit of exactly the files it touched, with the `Work:`, `Supersedes:` or `Decision:` trailers there. Never add them to a code commit, and never commit the root by hand around the CLI. Others' staged and edited files are left alone; nothing is pushed.
- Edits you make by hand (a unit's `DESIGN.md`, a hand-ticked Harvest line) are not saved until `dp save [<unit|record>…] [--message "…"]`; with no argument it saves everything under the root. Run it when you have finished editing. `status` shows `N unsaved` (`unsaved` in `--json`) for what is waiting.
- When a save warns on stderr, the change itself was made and the exit code is the change's: do not repeat the command. Fix what the warning names (for instance a failing hook), then `dp save`.
- Commands on one saved repo take one lock, so a command may wait for another agent's. A lock left by a dead process is taken over; one whose holder cannot be checked (another host or user) is waited out for up to an hour. A dev-proc started by a hook of that repo while its parent holds the lock fails at once instead of waiting.
- `close`, `drop`, `new --from` and `record --supersedes` save the last version before they delete.
- Refused, with the reason: a save on a detached HEAD or during a rebase or bisect (check out the branch, finish or abort it), and the save of a unit holding a repo of its own (move it out). A named path through a symlink that a repo tracks refuses every command that changes the root, before anything is written: name the real path instead.

### Not saved by dev-proc

A root found by searching, or one that is not its repo's top and has not been offered by that repo, is not saved by dev-proc. A refusal names which condition failed.

- **In no repo, or git-ignored in the repo it sits in:** no history, so `close` and `record --supersedes` move files to `closed/` and `dig` reads them there. Nothing to commit.
- **Part of a larger repo of your own and not ignored there, with no committed offer:** commit its files by hand in that repo, as `close`, `drop` and `record --supersedes` refuse files HEAD does not hold. In the team's repo it belongs git-ignored instead (`check` warns), so its ids never reach the team's history.

### Closing order (out-of-band and no-history roots)

- **Saved out-of-band root:** nothing to commit; `dp close <id>` saves the last version, deletes, and saves the deletion.
- **Out-of-band root in a larger repo of your own that has not opted in:** commit the unit's last state by hand in that repo, then `dp close <id>`, then commit the deletion there.
- **Root with no history:** `dp close <id>` moves the unit to `closed/`.
