---
name: dev-proc
description: "How work is run in this repo. Work is organised into units (task, slice, wave, milestone, project), each moving through initialize, execute and finalize. Units are tracked in `.work/` documents that hold living state and are deleted at finalize, while git commits (`Work:` trailers) carry the chronological log and decision records and learnings are kept. Use when starting, resuming, planning, re-scoping, committing, finishing or scrapping any piece of work; when the user mentions a task, slice, wave, milestone, project, the backlog, a decision or a learning; and before changing code in any repo: run its `dev-proc status` first, and when that names a root, follow this skill; when it finds none (exit 3), the repo does not use dev-proc."
---

# dev-proc

This skill is the process for working in this repo. It is **modal**: the current mode comes from the `.work/` files on disk, never from memory or chat. Always start by asking the CLI:

```sh
dp status                 # tree of active units with their phases
dp status slice/foo       # one unit (by id U-… or type/name): its mode, success criteria, and the gate to the next phase
```

If `dp` is unavailable, use the bundled script (`DP="chirp scripts/dev-proc.janet"`, relative to this SKILL.md). Resolve the script to an absolute path and substitute `chirp "/absolute/path/to/scripts/dev-proc.janet"` for `dp` from the target checkout.

The first line of `status`, `root: <dir>`, is the work dir this directory uses (Where the work dir is, below), marked `(out-of-band)` for a `dev-proc.root`; work and records go there, never in a `.work/` you found by looking. Exit 3 means none is found from here: there is no dev-proc work here until someone runs `init`.

Then follow the section for that unit's mode below. `dp help` lists every command.

## Model

| Unit | Done when… |
|---|---|
| project | its purpose is achieved, or it is abandoned |
| milestone | an externally meaningful capability exists |
| wave | a set of slices that don't depend on each other (so they can run in parallel) are all integrated |
| slice | a thin vertical change is shippable on its own |
| task | one coherent change is made, with evidence |

- **Identity:** each unit has an id `U-<ident>` and a kebab-case name; `<type>/<name>` is its label. The id never changes, even when the unit is rescoped or renamed, and names may be reused after a unit is deleted, so history (trailers, `parent`, `dig`) always uses the id. Commands accept the label as a shorthand for active units.
- **Tree:** a unit's `parent` must be a *higher* level, but levels can be skipped (sparse hierarchy). A lone task is fine.
- **Recursion:** every unit runs initialize → execute → finalize. A parent's execute loop mostly spawns, steers and closes its children.
- **Owner:** a person and/or an agent, listed in `owner`.
- **Where the work dir is:** a repo may have several work dirs (e.g. one per project in a monorepo), so a command that works on one root takes the first of these that is set:
  1. `--root`, whose default is `DEV_PROC_ROOT`;
  2. `git config dev-proc.root` (in a git repo only);
  3. the nearest work dir from the current directory up to the repo top, which in a linked worktree is that worktree's top, so its own copy. Outside a git repo, up to `/`.

  A named root (1 or 2) that does not exist, and finding none, fail as "No work dir" below says. `init` creates its `dir` argument's work dir, else the first of 1 and 2 that is set, else one in the current directory. In a repo, `find` and `check` instead cover every work dir git tracks or would track anywhere in it, plus `dev-proc.root`, and not `--root`. Outside a repo they cover the one root.
- **Work dir name:** a directory can rename its work dir for everyone with a committed `.dev-proc.toml` holding `work_dir = ".tasks"`. The setting covers that directory only, not the ones below it. Without the file the name is `.work`; wherever this skill says `.work/`, read that directory's name; the lookup above asks each directory for its own. `check` warns about a `.work` left beside the renamed dir. A git-ignored `.dev-proc.toml` is skipped, with a warning. Its other key, `save = true`, offers that work dir to dev-proc's saves (Saving an out-of-band root); it must be a boolean.
- **Untrusted checkouts:** a work dir arrives with whatever a checkout commits, so dev-proc never lets the checkout choose what it reads or where it writes. A document or directory that is a symlink is not followed (and nothing is created through one), a document over 1 MiB or one that is not a regular file (fifo, device) is not read, and the documents one command reads have a 64 MiB budget between them, and the directory entries it lists share a budget of 50,000; past it, the folders not yet listed are reported, not read. What `report`, `dig` and `log` read from git history is bounded the same way: a committed document over 1 MiB is not read (`report` shows that unit's parent as unknown, with the reason, and `dig` prints a note for it), and what they read from git counts against the budget, so a log past it fails the command instead of being cut short. Every other git read is capped at 64 MiB on its own and fails past it. Each shows as a problem on its unit, record or root in `check`, `status` and `status --json`. A ref's symbol is looked up only in a regular, small file whose real path is inside the repo the ref resolves in and neither git-ignored nor in that repo's git dir. A team work dir found by searching (a `.work` or a `.dev-proc.toml` work_dir) that is itself a symlink, or leads outside the repo, is refused, and so is a `work_dir` of `.git`; a plain git-ignored one is fine. Outside a git repo there is no repo to keep a work dir inside, so that check is skipped there. A root you name yourself (`--root`, `DEV_PROC_ROOT`, `dev-proc.root`) is your choice and stays exempt. A committed `save = true` decides only whether a root you named in that repo is committed, never which root or which repo, and is not read for the repo you run in. The limits are fixed in the script, not settings.
- **Out-of-band root:** for work of your own that the team should never see, set `git config dev-proc.root <path>`. The path can have any name and sit anywhere: relative to the repo top, absolute, or `~/…`. It is clone-local (or global) git config, so it never lands in the repo. Its place in the lookup is above. Its refs resolve against the repo the command runs in, unless they name theirs (next point). The commit hooks and `trailers` never ask for it or name it, and `close` and `record --supersedes` print no trailer for it, so its ids stay out of team commits. Keep it outside the repo or git-ignored (`.git/info/exclude`); `check` warns otherwise. The commit rules (Every commit) are for team roots only; what an out-of-band root gets is in Saving an out-of-band root. `dig` and `log` search that repo.
- **Refs that name their repo:** one root can serve several repos (each sets `dev-proc.root` to it), and a plain ref resolves only in the repo the command runs in, so a ref into another repo is written `<repo>:<path>[#symbol]`. The name maps to a checkout's top in the person's own git config, `git config --global dev-proc-repo.<repo>.path <checkout>` (absolute or `~/…`), never in a work dir, so a checkout cannot choose where dev-proc reads. A ref naming the repo the command runs in resolves in the current checkout, a worktree included, so uncommitted work counts as it does for a plain ref. A name nobody mapped, or a mapping that is not a checkout's top, is a problem on the record in `check`.
- **Pinned options:** an option that holds for every command takes its default from a `DEV_PROC_<NAME>` environment variable; the command line still wins. Today that is `DEV_PROC_ROOT` for `--root`, an absolute path. Set it per directory with direnv (`export DEV_PROC_ROOT=$PWD/.mine` in an `.envrc`) and every command run there, `init` included, uses that work dir, in or out of a git repo. It is an alias for `--root`, not a second `dev-proc.root`, so `find` and `check` do not cover it.
- **Directives channel:** the owner's orders (a phase change, a note, a priority, a drop, a release) arrive in one shared file that dert appends to and dev-proc only reads. `git config --global dev-proc.directives <file>` names it; only the global config counts, so a clone cannot choose what dev-proc reads, and `--directives` and `DEV_PROC_DIRECTIVES` override it (`status` then names the channel and where it came from, so a pinned one is never silent). Unset means no channel: `status` says nothing and `directives` exits nonzero. A bare repo has no main work tree to apply anything in, so its channel is a problem line. Either coding user can write the file, so it is read only after its path passes a walk from `/` (folders root's or the owner's and closed to group and others unless sticky, the file the owner's, in its folder's group, mode 0660; a failure is a problem line in `status` and `check` that names the owner's setup step) and under a byte cap, and each line is checked: a torn, malformed, wrong-typed, over-long, duplicate or early-lifecycle line is skipped and counted. `by` is a claim, never proof, and note text is printed escaped. `directives [--all] [--json]` lists what waits on someone, and `status` counts it; each directive reads as pending, pending (main checkout), applied, applied-uncommitted, applied-unfinished, superseded, orphaned, elsewhere, stale, blocked or withdrawn. An applied one carries a `Directive: O-…` trailer in its commit, or where there is no history an `owner (O-…):` line in the document's Notes (or legacy Log); `trailers` prints the trailer for the ones whose marked change is staged, `check-msg` accepts it and `dig O-…` finds it. `status --json` and `directives --json` give each directive a `state` of `pending`, `pending-main`, `applied`, `applied-uncommitted`, `applied-unfinished`, `superseded`, `orphaned`, `elsewhere`, `stale`, `blocked` or `withdrawn`; the status line counts `elsewhere` apart from the rest.
- **Applying a directive:** `apply <O-…>` makes the owner's change with the same transforms as `phase`, `priority`, `note`, `release` and `drop`, so the owner's order and an agent's own command cannot drift apart. It writes the change and its mark, a whole line `owner (O-…): <what changed>` in the target's `## Notes` (created on demand; legacy `## Log` marks stay recognised), in one temp-file replacement of one document: a crash mid-write cannot leave a truncated file or either half alone, and a second apply, from another session or a retry, sees the mark and refuses. Where the root has history it stages the change and prints the `Work:` and `Directive: O-…` lines to commit with (a backlog item has no unit of its own, so `Work:` names the root unit, as drive's backlog edits do); it never commits, so make one commit per directive. A drop in a team root is a deletion with no document to hold a mark, so its trailer is the mark; an item not as committed is refused, as the deletion would lose it. Where the root is out-of-band or ignored, even in a repo of its own, nothing in the repo changed and no trailers print; a drop appends its mark, then moves the item to `closed/`, and a crash in between reads applied-unfinished, which `apply` completes. `apply` acts only on a pending directive, and only in the checkout's main work tree: a linked worktree, another clone, a stale, superseded, withdrawn, orphaned or blocked directive, or one already applied is refused with its state and why, and the owner's move is to withdraw it or issue it again. An applied-uncommitted one is refused too, but prints the trailers to commit with. A note is an instruction: its mark records it, and acting on it is ordinary work on the unit within its scope.
- **Outside a git repo:** dev-proc also runs in a directory that is in no git repo. `dev-proc.root` is not read there. Refs resolve against the work dir's parent. `trailers`, `check-msg`, `check --staged`, `hooks` and `report` need git and say so. Such a work dir has no history (next point).
- **No work dir:** a command that needs one and finds none exits 3 (`check` and `find` too, in a repo with no work dir at all; the commit hooks `check --staged --hook` and `check-msg` stay silent and exit 0 there, so a repo that does not use dev-proc never has a commit blocked), with nothing on stdout, where every other failure exits 1 or 2. A program scanning many directories (`status --json`) tells "no dev-proc work here" from "dev-proc failed" by that code, not by matching the message. A root you named that does not exist (`--root`, `DEV_PROC_ROOT`, `dev-proc.root`) is a failure (2), not "no work here": you asked for it.
- **Not found:** a unit or record a command names (an argument, `--parent`, `--from`, `--supersedes`, `close --decision`), by id or label, that is not active exits 4, with nothing on stdout. A viewer showing a unit can tell one closed meanwhile from dev-proc failing. A malformed id or an ambiguous label is a usage error (2), and `dig` and the commit-msg hook are unchanged.
- **No history:** a work dir in no git repo, or git-ignored in the one it sits in, has no history to keep what `close` and `record --supersedes` remove. There they move the files to the work dir's `closed/` instead of deleting them, and `dig` reads them from there, and also where the root has history now, for what it kept before. `status`, `find` and `check` never look in `closed/`.
- **A repo git refuses:** When Git refuses the current checkout, discovery stays inside it. Changes require an explicit `--root` or `DEV_PROC_ROOT`, since Git cannot supply your private `dev-proc.root`. Omit the directory argument to `init` in that case. A repo that is there but that git fails on (dubious ownership, a broken `.git`) is not "no history": taking it for that would split a root's archive by which user closed the unit. `close`, `drop`, `record --supersedes`, `apply`, `dig` and `log` fail before changing anything, with git's reason and, for ownership, the exact `git config --global --add safe.directory <top>` to run. `status` and `check` still work and list it as a problem of the root.
- **No file is deleted that history does not hold:** where a root has history, whether a team root or an out-of-band one in a repo of its own, `close`, `drop`, `apply` of a drop in a team root and `record --supersedes` refuse, naming the files, when anything under what they delete is not in HEAD as it is on disk, found by comparing the disk with HEAD itself, not through the index, so that a file counts as held when a commit of it would store what HEAD holds (eol attributes and clean filters apply): untracked, edited (whatever the index flags say), ignored files, and a nested repo or other odd entry alike. Commit first; an ignored file needs `git add -f`, or the work dir must stop being ignored. `new --from` moves the item's text into the unit, so it needs no commit.

## Files

```
.work/
  <type>/U-<ident>-<name>/STATE.md   required: the unit's front matter and cursor
  <type>/U-<ident>-<name>/DESIGN.md  optional
  <type>/U-<ident>-<name>/PLAN.md    optional
  backlog/B-<ident>-<slug>.md    curated candidate work
  decisions/D-<ident>-<slug>.md  durable
  learnings/L-<ident>-<slug>.md  durable
```

**Ephemeral** (units and backlog) may hold *what*, *how* and *why*. **Durable** (decisions and learnings) may hold **only why plus cues** (`refs: path#symbol`, or `repo:path#symbol` into another repo). Code rarely lies about what it does and how; prose copied from code drifts. `check` verifies every ref still resolves and flags code blocks and step-by-step lists in durable docs.

Front matter (YAML whose values are strings or lists of strings; an empty value is an empty list):
- **Unit `STATE.md`:** `phase`, `parent?` (a unit id), `owner`, `created`, `success_criteria`, `awaiting?`, `awaiting_since?` (`YYYY-MM-DD`, the local calendar day the hold began; `check` validates the calendar date and warns if set without `awaiting`, and `release` / `apply` of `release` clears both). The id, type and name come from the path, so they are never repeated.
- **Decision:** `status` (`accepted`/`proposed`), `importance?`, `date`, `read_if`, `refs`, `supersedes?`.
- **Learning:** `date`, `read_if`, `refs`.
- **Backlog item:** `created`.

**Importance** says how much rests on a decision, so a reader knows what not to overturn lightly. It is `cornerstone` or `structural`, one spelling each; a decision without the field is local, and writing `local` is refused. `check` refuses any other value, `importance` on a record that is not a decision, and a decision `status` other than `accepted` or `proposed`.

| Importance | What rests on it | Overturning it |
|---|---|---|
| `cornerstone` | the whole project | changes the project's purpose, or an invariant every subsystem assumes |
| `structural` | several units, or one subsystem's shape | means rework across units |
| local (no field) | the reason for one mechanism or value | is one unit's change |

`record decision … --importance <level>` sets it at creation and `dp importance D-… <cornerstone|structural|none>` changes it (`none` makes the decision local). `find` shows each decision hit's importance, and `status` ends with the cornerstones by id and title.

**A cornerstone is the owner's call.** An agent makes a decision a cornerstone, lowers or removes one, or supersedes one (`record --supersedes`) only on the owner's word, given for that decision. Lowering, removing and superseding a cornerstone are refused without `--force`, and the refusal names it. `--force` is a speed bump that makes you stop and ask; it is not the owner's consent, so never pass it without their answer. Raising a decision to cornerstone needs no flag, so the rule is what holds it. A decision that supersedes a cornerstone does not inherit its rank: it is local unless `record` is also given `--importance`, so ask the owner for the replacement's importance along with the supersede.

`read_if` lists the common reasons a future reader would need the document. Before loading durable docs, run `dp find "<what you're about to do>"` to list the records whose `read_if` matches, and read only those. `dp status --json` still lists every record's title and `read_if`. For a program that shows the state, `status <unit|record> --json` adds the document's `sections` (an array of `{heading, text}` in document order, template comments removed) and a unit's `## Harvest` items (`{kind, text, done}`), and `status --json --detail` adds them to every entry in the tree, plus every unit's `success_criteria` and `gate` as `status <unit> --json` gives them. Units also show `created`, `awaiting` and `awaiting_since`, records the rest of their front matter fields (`created`, `date`, `status`, `importance`, `priority`, `needs` as strings, `refs`, `supersedes` as arrays); an unset or empty field is left out.

Every id is a kind prefix (`U` unit, `D` decision, `L` learning, `B` backlog) plus 80 crypto-random bits in base32 (RFC 4648, 16 chars), e.g. `D-K7Q2M4XWZ3PB5N6R`. Ids are unique without coordination, so parallel branches never collide and an id is never reused. Refer to things by id; names and slugs are only for humans.

## Modes

### idle (no unit covers the work)
Curate the backlog: merge duplicates, drop stale items (`dp drop B-…`, which removes the file as `close` does a unit), and keep it short. `dp priority B-… <n|none>`, `dp note B-… "text"` (appends to its Notes) and `dp release <unit|B-…>` (lifts `awaiting` or `needs`) change one item each; every command that names an item exits 4 when it is not active. A backlog file is a candidate, not a commitment. To start work: `dp new <type> <name> [--parent <unit>] [--from B-…] [--with design,plan]`. `--from` consumes the backlog item into `STATE.md`. To carry acceptance criteria into the unit, put one outcome per line under `## Done-when` in the backlog body. A leading `- ` is optional. These lines fill `success_criteria` in order, followed by any `--criterion` values.

A unit or record should take one command, not a command plus a hand edit, and the result still shows in the diff: `new` and `record` can fill fields and sections and pass the execute gate as they create, and print just the id for scripts (`dp help`). Dates are the local calendar day, the day the person working sees.

### initialize
Establish **purpose, scope, context, constraints, resources, ownership and success criteria** in `STATE.md` (plus `DESIGN.md`/`PLAN.md` when the unit is big enough to need them). Run `dp find "<the unit's purpose>"` and read what it lists. The gate to execute requires a non-empty `owner` and observable `success_criteria`: `dp phase <id> execute`.

### execute (loop)
Repeat: **plan → act → inspect evidence → adapt → persist.**
- **Git records what happened; `STATE.md` describes what is true now; each unit has one writer.** There is no `## Log` section: commits carrying `Work: U-…` are the chronological log. Edit `STATE.md` only when living state changes (phase, scope/criteria, `awaiting`/release, `Next` cursor handoff, Evidence, Harvest, rescope, finalize), not on every code commit. Parallel workers sharing one unit commit code-only (with `Work: U-…`) and report evidence/harvest to the unit's single writer; workers needing independent living state get distinct child units created before branching. Parent units (`project`/`milestone`/`wave`) belong to the coordinating lead and change only for real scope, plan, gate, evidence or ownership updates.
- Keep `## Next` current while the unit has no open children or is held (`awaiting` set); it is the cursor, so rewrite freely (what is about to happen, and for a held unit the reason first, which lasts as long as the hold). A parent that is not held keeps none: its present is its open children and its remaining plan lives in Scope or `PLAN.md`; once a hold is lifted, clear the leftover Next. `dp note` writes `## Next`, `## Evidence` and `## Harvest`, so keeping them current costs one command.
- Include this in worker briefs and follow it yourself. Keep a long command in one shell through exit. For an external condition, use `waitfor` with a deadline instead of shell polling. For example, `waitfor --file build.log --contains "build complete" --timeout 10m` waits for a marker. Use `--pid` for a known process or `waitfor --timeout 2m --until -- test -s result.txt` for a repeatable check. Add `--pid` of the process writing the file (`--file build.log --contains "build complete" --pid 4242`) and a writer that ends without the marker ends the wait at once with exit 4. Inspect a timeout (exit 3) before retrying.
- Put proof against the criteria in `## Evidence`.
- The moment you notice a decision, a learning or deferred work, add a `- [ ] decision|learning|backlog: …` line to `## Harvest` (or record clear durable records directly with `dp record`, since each has its own random-ID file and never conflicts). Finalize depends on this list. Friction with the way of working itself goes in as `- [ ] process: …` and feeds the retrospective.
- When using `dp phase <id> <phase> --force`, explain the override in the commit message (in a root with no git history, `phase --force` records a note in `## Notes`).
- If the unit turns out to be the wrong size or in the wrong place, re-scope (see below) rather than letting it sprawl.

When the criteria hold (or the unit should stop), `dp phase <id> finalize`.

### finalize
Choose a branch: **deliver** or **scrap**.
1. **Verify:** check each success criterion against the Evidence. For a scrap, verify that nothing half-done is left in a misleading state.
2. **Harvest** every unchecked item in `## Harvest`, ticking each one off:
   - reasoning → `dp record decision "<title>" --read-if "…" --ref [repo:]path#symbol [--importance structural]` (Importance, above; cornerstone only on the owner's word)
   - discoveries → `dp record learning "<title>" …`
   - unfinished or deferred work → `dp record backlog "<title>"`
   - anything else → the closing commit message
3. **Scrap** always gets a decision record saying why the work was abandoned; that is the most valuable "why" there is. What happens to the code (revert, delete the branch, keep it) is decided case by case with the owner, never automatically.
4. **Package and hand off:** make sure the artefacts are usable; update the parent's `STATE.md` only when the parent's own scope, plan, gate, evidence or ownership changed (git already records the child's delivery).
5. **Retrospective (optional, never forced):** briefly ask whether anything about *how* we worked should change: the process, this skill, `CLAUDE.md`, tooling, agent roles. Start from any `process:` items in Harvest. Act only on what is genuinely worth changing: make a small change now in its own commit, or record a backlog item for a bigger one. If nothing comes to mind, skip this step and write nothing; ritual reflections are noise.
6. **Remove:** `dp close <id>` (or `close <id> --scrap --decision D-…`). It refuses while children are open, the phase isn't finalize, or Harvest has unchecked items, and, where there is history, files HEAD does not hold as they are on disk, so a deleted unit's last version is always one `dig` can show. What to do depends on the root:
   - **Team root:** include the unit's final `STATE.md` edits (evidence, harvest ticks, finalize phase) in the last meaningful commit so HEAD holds the final version, then run `close` and commit the deletion together with the harvested records, with the trailers `Every commit` describes.
   - **Saved out-of-band root:** nothing to commit; `close` saves the last version, deletes, and saves the deletion.
   - **Out-of-band root that is part of a larger repo of your own that has not opted in:** commit the unit's last state by hand, then `close`, then commit the deletion.
   - **Root with no history:** `close` moves the unit to `closed/`.

## Every commit

These rules are the team root's. They never apply to an out-of-band root: its ids stay out of code commits (Saving an out-of-band root, below).

- **Every commit advancing a unit carries `Work: U-<id>`.** Use `git commit -m "…" --trailer "Work: U-…"` (or place trailers in the final block). Edit `STATE.md` only when living state changes — not on every code commit.
- **Trailers** make history searchable and conflict-free. `Work:` takes the unit id, never the label. Use one per unit the commit advances, most specific first:
  ```
  Work: U-Q4M7ZK2XPA3LBN5C
  Supersedes: D-K7Q2M4XWZ3PB5N6R      # when a decision replaces another (record --supersedes deletes the old file)
  Decision: D-3HVN7TQ2ALW5EXKC        # on a scrap commit
  ```
  Put all trailers, `Co-Authored-By` included, in one block that ends the message, with no blank line inside it; keep the final block all trailers. git's trailer parser (`interpret-trailers`, `%(trailers)`) reads only that last paragraph, and only when it is mostly trailers, so a `Work:` paragraph followed by a blank line and `Co-Authored-By`, or a `Work:` line mixed into prose, is invisible to it. dev-proc itself finds `Work:` lines anywhere in a message, so old history stays readable.
- `dp trailers` prints the `Work:` lines for units whose files are staged and `Directive:` lines for applied directives whose marked change is staged, reminds on stderr to keep them in the final block, and leaves out ancestors (one valid trailer satisfies `check-msg`, and `parent` reaches the rest). For code-only commits with no `.work/` changes staged, pass `--trailer "Work: U-…"` directly.
- `dp hooks install` adds pre-commit (`check --staged --hook`) and commit-msg (`check-msg`) checks. `check --staged` lints every team work dir without requiring `STATE.md` edits on code commits. The commit-msg check flags missing or malformed `Work:` trailers and each `Work:` line that `git interpret-trailers --parse` does not return. It reads the comment prefix from git's own template lines in the message file, falls back to `core.commentString`/`core.commentChar`, and skips that check when the prefix is `auto` and no template shows it; a custom `trailer.separators` is not handled. They warn by default; `DEV_PROC_STRICT=1` makes them block.
- `dp check` before you hand off (on the integrated tree as well as individual branches).
- **Merging and squash-merge repos:** prefer history-preserving merges (such as `git merge --no-ff` or rebase-and-merge) for commits that open, rescope, finalize, or close units, so `log`, `dig` and `report` retain full lifecycle history. In squash-first repositories where code PRs are squashed onto the integration branch, open and close units on the integration branch and preserve `Work:`, `Directive:`, `Decision:` and `Supersedes:` trailers in the squashed commit message. If a unit's creation and closing commits are squashed together so `STATE.md` never appears in history, `dig`, `report` and `log` cannot reconstruct those squashed-away lifecycle commits.

## Saving an out-of-band root

`status` marks such a root `(out-of-band)`. An out-of-band commit has no code to tie to, so it is only a save point that `close` and `dig` rely on; an agent that forgets it loses history, so where dev-proc can commit, it does, and the rules above (docs in the code commit, `Work:` trailers on code commits) do not apply.

**Saved by dev-proc:** a root you named (`--root`, `DEV_PROC_ROOT`, `dev-proc.root`) whose real path is the top of a git repo of its own, or is the work dir of a directory whose `.dev-proc.toml`, committed in that repo, sets `save = true`, when that repo is not the one you run in. Naming is the trust boundary: committing runs that repo's hooks and config, which a checkout must not choose. A larger repo's commits belong to whoever reads that repo, so only the repo itself can offer one of its work dirs for saves; the repo you work in never can, since its commits carry code and docs together. The offer binds to the real path and to what HEAD holds: the file must be a regular file in HEAD beside the root, its `save` and `work_dir` (default `.work`, which must be the root's name) are read from that commit, and an edit of the working copy changes nothing until it is committed. The repo you work in is judged by repo, so a linked worktree of it never offers either. The commit holds only the root's own paths.
- Each command that changes the root is one commit of exactly the files it touched, with the `Work:`, `Supersedes:` or `Decision:` trailers there. Never add them to a code commit, and never commit the root by hand around the CLI. Others' staged and edited files are left alone; nothing is pushed.
- Edits you make by hand (a unit's `DESIGN.md`, a hand-ticked Harvest line) are not saved until `dp save [<unit|record>…] [--message "…"]`; with no argument it saves everything under the root. Run it when you have finished editing. `status` shows `N unsaved` (`unsaved` in `--json`) for what is waiting.
- When a save warns on stderr, the change itself was made and the exit code is the change's: do not repeat the command. Fix what the warning names (for instance a failing hook), then `dp save`.
- Commands on one saved repo take one lock, so a command may wait for another agent's. A lock left by a dead process is taken over; one whose holder cannot be checked (another host or user) is waited out for up to an hour. A dev-proc started by a hook of that repo while its parent holds the lock fails at once instead of waiting.
- `close`, `drop`, `new --from` and `record --supersedes` save the last version before they delete.
- Refused, with the reason: a save on a detached HEAD or during a rebase or bisect (check out the branch, finish or abort it), and the save of a unit holding a repo of its own (move it out). A named path through a symlink that a repo tracks refuses every command that changes the root, before anything is written: name the real path instead.

**Not saved by dev-proc:** a root found by searching, or one that is not its repo's top and has not been offered by that repo. The refusal names which condition failed.
- In no repo, or git-ignored in the repo it sits in: no history, so `close` and `record --supersedes` move files to `closed/` and `dig` reads them there. Nothing to commit.
- Part of a larger repo of your own and not ignored there, with no committed offer: commit its files by hand in that repo, as `close`, `drop` and `record --supersedes` refuse files HEAD does not hold. In the team's repo it belongs git-ignored instead (`check` warns), so its ids never reach the team's history.

## Re-scoping

`dp rescope <unit> [--type t] [--name n] [--parent <unit>|none]` handles split-outs, promotions, demotions and re-parenting. It moves the directory and updates the heading and `parent`; the id stays, so children and past trailers stay valid, and git history records the move. To split a unit: create the new sibling or child units with `new`, move the relevant scope across, then rescope or narrow the original.

## Archaeology

Per-unit commit history lives in git. `dp log <unit> [--since <date>] [--limit <n>] [--json]` lists direct commits advancing one unit reachable from `HEAD`, newest first, combining commits carrying a `Work: <id>` trailer with commits touching the unit's folder (across rescopes and merged branches; merge commits count on the path pass when a unit file differs from every parent under git's combined diff — such as conflict resolutions or two-sided same-file merges — while one-sided merges do not), deduplicated before `--limit` is applied. Active units accept a label or `U-…` id; closed units require their `U-…` id. On a work dir with no git history, `log` prints a clean message (`[]` with `--json`) and exits 0.

Deleted documents stay in git history. `dp dig <U-… | D-… | L-… | B-… | O-…>` lists commits carrying that id's trailer and prints the last version of the deleted files, and what the root's `closed/` holds for it. A superseded decision is found the same way, through the `supersedes:` field and the `Supersedes:` trailer.

For an overview of a stretch of history, `dp report [<range>] [--since <date>]` lists the units delivered, scrapped and still open, with their commit counts and parents, and the records added and removed. The default range is the last tag to HEAD. It reads only git, so uncommitted work is left out.

## Skillset contract

dev-proc is the router of a skillset. Sibling skills (e.g. design, decide, review, finalize helpers) must:
- read and change state **through this CLI** (or by editing the documents in the formats above), never through a private format;
- respect the ephemeral/durable split and the trailer convention;
- start from `dp status` like this skill does.
