---
name: dev-proc
description: "How work is run in this repo. Work is organised into units (task, slice, wave, milestone, project), each moving through initialize, execute and finalize. Units are tracked in `.work/` documents that hold living state and are deleted at finalize, while git commits (`Work:` trailers) carry the chronological log and decision records and learnings are kept. Use when starting, resuming, planning, re-scoping, committing, finishing or scrapping any piece of work; when the user mentions a task, slice, wave, milestone, project, the backlog, a decision or a learning; and before changing code in any repo: run its `dev-proc status` first, and when that names a root, follow this skill; when it finds none (exit 3), the repo does not use dev-proc."
---

# dev-proc

Modal process: current mode comes from `.work/` on disk, never memory or chat. Always start with the CLI:

```sh
dp status                 # tree of active units with their phases
dp status slice/foo       # one unit (id U-… or type/name): mode, criteria, gate to next phase
```

If `dp` is unavailable, use the bundled script (`DP="chirp scripts/dev-proc.janet"`, relative to this SKILL.md): resolve it to an absolute path and substitute `chirp "/abs/path/to/scripts/dev-proc.janet"` for `dp` from the target checkout.

The first line of `status`, `root: <dir>`, is the active work dir; work and records go there, never in a `.work/` found by looking.
- **Exit 3** means no work dir is found here (no dev-proc work until `init`). Any other nonzero exit (**1**/**2**, or **4** when a named unit/record is not active) is a failure or error, never "no dev-proc here".
- **Root kind & private-id ban:** `(out-of-band)` marks a `dev-proc.root`. **Never** put an out-of-band root's private ids in team/code commits. Read [roots-and-saving.md](references/roots-and-saving.md) **before** configuring, changing, saving or closing anything in an out-of-band, renamed (`.dev-proc.toml`), cross-repo, outside-git, or no-history root.
- **Directives:** if `status` reports waiting directives, read [directives.md](references/directives.md) **before** running `dp directives` or `dp apply`.

Follow the unit's mode below. `dp help` lists every command.

## Model

| Unit | Done when… |
|---|---|
| project | its purpose is achieved, or it is abandoned |
| milestone | an externally meaningful capability exists |
| wave | a set of independent slices (runnable in parallel) are all integrated |
| slice | a thin vertical change is shippable on its own |
| task | one coherent change is made, with evidence |

- **Identity:** each unit has an immutable, never-reused id `U-<ident>` and kebab-case name (`<type>/<name>` is its label). Names may be reused after deletion, so history (trailers, `parent`, `dig`) always uses the id, while active commands accept the label. Other prefixes: `D` decision, `L` learning, `B` backlog.
- **Tree & recursion:** `parent` must be a *higher* level; levels may be skipped (a lone task is fine). Every unit runs initialize → execute → finalize; a parent's execute loop mostly spawns, steers and closes children. `owner` lists a person and/or agent.
- **Ephemeral vs durable:** units and backlog (ephemeral) hold *what*, *how* and *why*; decisions and learnings (durable) hold **only why plus cues** (`refs: path#symbol`, or `repo:path#symbol` — read [roots-and-saving.md](references/roots-and-saving.md) before cross-repo refs). Code shows what and how; copied prose drifts. `dp check` verifies refs resolve and flags code blocks and step lists in durable docs.
- **Finding durable docs:** run `dp find "<what you're about to do>"` first to list records matching `read_if`, and read only those.

## Modes

### idle (no unit covers the work)
Curate the backlog: merge duplicates, drop stale items (`dp drop B-…`, which removes the file as `close` does a unit), keep it short. A backlog file is a candidate, not a commitment.
- `dp priority B-… <n|none>` sets/clears priority; `dp note B-… "text"` appends to Notes.
- `dp hold <unit|B-…> "reason"` parks on the owner (`awaiting: owner`, `awaiting_since: YYYY-MM-DD`, leading `## Next` line on a unit — re-holding preserves `awaiting_since`; `needs: owner` and a note on a backlog item); `dp release <unit|B-…>` clears `awaiting` + `awaiting_since`, or `needs`.

Start work with `dp new <type> <name> [--parent <unit>] [--from B-…] [--owner "<who>"] [--criterion "<observable>"] [--with design,plan] [--execute]`. `--from` consumes the backlog item into `STATE.md`; `## Done-when` lines (leading `- ` optional) fill `success_criteria` in order before any `--criterion` values. Prefer one-command `dp new` / `dp record`; read [schemas-and-records.md](references/schemas-and-records.md) **before** hand-editing front matter beyond unit initialization, changing importance/status, using advanced creation flags (`--body-file`, `--id`), or parsing `--json`.

### initialize
Establish **purpose, scope, context, constraints, resources, ownership and success criteria** in `STATE.md` (via `--owner` / `--criterion` on `dp new` or by editing `STATE.md`, plus `DESIGN.md`/`PLAN.md` when needed). Run `dp find "<the unit's purpose>"` and read what it lists. Execute gate: non-empty `owner` and observable `success_criteria` → `dp phase <id> execute`.

### execute (loop)
Repeat: **plan → act → inspect evidence → adapt → persist.**
- **One writer; git is the log:** `STATE.md` holds living state, not a log — commits with `Work: U-…` are the chronological log. Leave a unit's existing `## Log` intact, never append to it, and use `dp log` for history. Edit `STATE.md` only when living state changes (phase, scope/criteria, hold/release, `Next`, `Evidence`, `Harvest`, rescope, finalize), not on every code commit. Parallel workers sharing a unit never edit `STATE.md` or `.work/` and do not run `dp record` in the shared work dir: they commit code-only (`Work: U-…`) and report evidence and harvest candidates to the unit's single writer. Workers needing independent living state get distinct child units before branching. Parent units (`project`/`milestone`/`wave`) belong to the coordinating lead and change only for real scope, plan, gate, evidence or ownership updates.
- **Next:** keep `## Next` current while the unit has no open children or is held (`awaiting` set); rewrite freely (what is next, with the hold reason first while held). An unheld parent keeps none (its present is its open children; remaining plan lives in Scope or `PLAN.md`); clear leftover Next on release. `dp note` writes `Next`, `Evidence` and `Harvest`; on a held unit, `dp note <unit> next` keeps the leading hold reason and writes below it.
- **Evidence & Harvest:** the unit's single writer puts proof against criteria in `## Evidence` and adds `- [ ] decision|learning|backlog: …` to `## Harvest` when noticed (or runs `dp record` directly for clear durable records, since random-ID files never conflict), plus `- [ ] process: …` for process friction. Finalize depends on `## Harvest`. Shared workers report evidence, candidate records and process friction to the writer instead.
- **Long runs & `waitfor`:** follow this and put it in worker briefs. Keep a long command in one shell through exit. For external waits, use `waitfor` with a deadline instead of shell polling (`--file build.log --contains "build complete" --timeout 10m`, `--pid <pid>`, or `--timeout 2m --until -- test -s result.txt`). Pass `--pid` of a file writer so a writer exiting without the marker ends the wait immediately (exit 4). Inspect a timeout (exit 3) before retrying.
- **Forced transitions:** `dp phase <id> <phase> --force --reason "…"` requires a reason: saved roots put it in the save commit, no-history roots write it to `## Notes`, and team roots print `Force reason:` for the commit message.
- **Re-scoping:** use `dp rescope <unit> [--type t] [--name n] [--parent <unit>|none]` rather than letting a unit sprawl (moves dir, updates heading/`parent`, keeps id, git records move). To split: create sibling/child units with `new`, move scope, then rescope or narrow the original.

When criteria hold (or to stop), run `dp phase <id> finalize` (pass `--scrap` when scrapping; on delivery, warns on stderr if `## Evidence` is empty or template text).

### finalize
Choose **deliver** or **scrap**:
1. **Verify:** check each criterion against `## Evidence` (for a scrap, ensure nothing half-done is left misleading).
2. **Harvest** every unchecked item in `## Harvest`, ticking each off:
   - reasoning → `dp record decision "<title>" --read-if "…" --ref [repo:]path#symbol [--importance structural]` (cornerstone only on owner consent)
   - discoveries → `dp record learning "<title>" …`
   - deferred work → `dp record backlog "<title>"`
   - anything else → closing commit message
3. **Scrap** always gets a decision record stating why; code fate (revert, delete branch, keep) is decided case by case with the owner, never automatically.
4. **Package & hand off:** ensure artefacts are usable; update the parent's `STATE.md` only if the parent's own scope, plan, gate, evidence or ownership changed.
5. **Retrospective (optional, never forced):** starting from `process:` Harvest items, ask briefly if *how* we worked merits a change (small change in its own commit, or backlog item); otherwise skip and write nothing.
6. **Remove:** `dp close <id>` (or `close <id> --scrap --decision D-…`). Refuses open children, non-`finalize` phase, unchecked Harvest, or (with history) files HEAD does not hold as on disk.
   - **Team root closing order:** include final `STATE.md` edits (evidence, harvest ticks, `finalize` phase) in the last meaningful commit so HEAD holds the final version, then run `dp close <id>` and commit the deletion with harvested records using team trailers below.
   - **Out-of-band or no-history root:** read [roots-and-saving.md](references/roots-and-saving.md) **before** closing.

## Owner consent, Importance, and safety stops

- **Cornerstone decisions (Importance):** a cornerstone is the owner's call. Raise a decision to `cornerstone`, lower or remove one, or supersede one (`record --supersedes`) **only** on the owner's explicit word for that decision. Lowering, removing, or superseding a cornerstone is refused without `--force` (naming it); `--force` is a speed bump to stop and ask, never consent — never pass it without their answer. Raising needs no flag, so this rule holds it. A replacement superseding a cornerstone does not inherit its rank (local unless `--importance` is given); ask the owner for its importance too. Read [schemas-and-records.md](references/schemas-and-records.md) **before** changing importance.
- **Holds & worker boundaries:** honour `awaiting`/`needs` holds, never force past owner gates, and keep parallel workers within the single-writer boundary.
- **No file deleted that history does not hold:** with history, `close`, `drop`, team-root `apply` of a drop, and `record --supersedes` refuse (naming files) if anything under the target differs on disk from HEAD — commit first (`new --from` moves text into the unit, needing no commit). Read [roots-and-saving.md](references/roots-and-saving.md) **before** resolving ignored-file or nested-repo refusals.
- **Refused repositories:** if git refuses the checkout (dubious ownership, broken `.git`), stop before any state-mutating or history command and read [roots-and-saving.md](references/roots-and-saving.md) first.
- **Untrusted checkouts & limits:** dev-proc never lets a checkout choose reads or writes; symlinks, non-regular files, oversized docs, and budget overruns are refused and flagged in `status`/`check`. Stop and read [trust-and-limits.md](references/trust-and-limits.md) **before** handling any trust, symlink, or budget error.

## Every commit (team roots)

Team roots only — never apply to out-of-band roots.

- **Every commit advancing a unit carries `Work: U-<id>`.** Use `git commit -m "…" --trailer "Work: U-…"` (or place in the final trailer block). Do not edit `STATE.md` on routine code commits.
- **Final trailer block:** `Work:` takes the unit id, never the label; list one per unit advanced, most specific first:
  ```
  Work: U-Q4M7ZK2XPA3LBN5C
  Supersedes: D-K7Q2M4XWZ3PB5N6R      # when record --supersedes replaces a decision
  Decision: D-3HVN7TQ2ALW5EXKC        # on a scrap commit
  ```
  Put **all** trailers (`Co-Authored-By` included) in one final paragraph with no blank line inside and no prose mixed in (`git interpret-trailers`/`%(trailers)` read only that final block when mostly trailers; dev-proc scans anywhere so old history stays readable).
- **Worktree binding (`dp bind`):** `dp bind <unit>` binds only the current worktree (worktree git dir, never repo-wide config) to an active team unit; `--clear` removes it; no args prints it. Out-of-band roots and closed units are refused. `dp status` shows the binding and flags closed/gone units. Trailers stay explicit (never auto-inserted).
- **`dp trailers`:** prints `Work:` for staged unit files (most specific first), adds the active bound unit if none are staged or binding differs, reminds on stderr to keep trailers in the final block, and omits ancestors (one valid trailer satisfies `check-msg`; `parent` reaches ancestors). For unbound code-only commits, pass `--trailer "Work: U-…"`; for `Directive:` trailers on staged directives, read [directives.md](references/directives.md).
- **Checks & hooks:** run `dp check` before handoff (individual branches and integrated tree). Read [hooks-and-archaeology.md](references/hooks-and-archaeology.md) **before** installing or debugging git hooks (`dp hooks install`).
- **Merging & squash-merge caveat:** prefer history-preserving merges (`git merge --no-ff` or rebase-and-merge) for open/rescope/finalize/close commits so `log`, `dig` and `report` keep full lifecycle history. In squash-first repos, open/close on the integration branch and preserve `Work:`, `Directive:`, `Decision:` and `Supersedes:` trailers in the squashed message; squashing creation and closure together hides `STATE.md` history from `dig`, `report` and `log`.

## References

Read the matching reference **before** performing any of these exceptional operations:

- **[Roots and saving](references/roots-and-saving.md)** — *When to read:* out-of-band roots, `.dev-proc.toml` renames, cross-repo `repo:path#symbol` refs, `DEV_PROC_ROOT`, outside-git/no-history roots, `dp save`/locks, closing out-of-band units, or repos git refuses. Example: `dp save --message "update design"` or `git config dev-proc.root <path>`.
- **[Schemas and records](references/schemas-and-records.md)** — *When to read:* `.work/` layout, hand-editing front matter beyond unit initialization, ID format, decision `importance`/`status`, advanced `new`/`record` flags (`--body-file`, `--id`), `status --json`/`--detail`, or exit codes (`0`–`4`). Example: `dp status --json --detail` or `dp importance D-… structural`.
- **[Directives](references/directives.md)** — *When to read:* directives channel setup, directive states, applying with `dp apply`, or recovering `applied-unfinished`/`applied-uncommitted`. Example: `dp directives --all` or `dp apply O-…`.
- **[Hooks and archaeology](references/hooks-and-archaeology.md)** — *When to read:* installing/debugging git hooks (`DEV_PROC_STRICT`), or querying history and `STATE.md` lag. Example: `dp hooks install`, `dp log U-… --since-state`, `dp dig U-…`, `dp report`.
- **[Trust and limits](references/trust-and-limits.md)** — *When to read:* symlink/non-regular-file refusals, 1 MiB/64 MiB/50,000 limits, ref symbol boundaries, or untrusted-checkout problems. Example: `dp check` (surfaces symlink, size, or budget problems).

## Skillset contract

dev-proc is the router of a skillset. Sibling skills (design, decide, review, finalize helpers) must:
- read and change state **through this CLI** (or the document formats in [schemas-and-records.md](references/schemas-and-records.md)), never a private format;
- respect the ephemeral/durable split and the trailer convention;
- start from `dp status` like this skill does.
