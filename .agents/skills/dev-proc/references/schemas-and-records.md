# Document Schemas, JSON Contracts, Record Administration, and Exit Codes

**When to read:** Before inspecting the `.work/` directory layout, hand-editing front matter beyond unit initialization, changing decision importance or status, using advanced `new`/`record` options (`--body-file`, `--id`), consuming `status --json` / `--detail`, or handling CLI exit codes (`0`–`4`).

## Directory layout

```
.work/
  <type>/U-<ident>-<name>/STATE.md   required: the unit's front matter and cursor
  <type>/U-<ident>-<name>/DESIGN.md  optional
  <type>/U-<ident>-<name>/PLAN.md    optional
  backlog/B-<ident>-<slug>.md    curated candidate work
  decisions/D-<ident>-<slug>.md  durable
  learnings/L-<ident>-<slug>.md  durable
```

## Front matter schemas

Front matter is YAML whose values are strings or lists of strings; an empty value is an empty list.

- **Unit `STATE.md`:** `phase`, `parent?` (a unit id), `owner`, `created`, `success_criteria`, `awaiting?`, `awaiting_since?` (`YYYY-MM-DD`, the local calendar day the hold began; `check` validates the calendar date and warns if set without `awaiting`, and `release` / `apply` of `release` clears both). The id, type and name come from the path, so they are never repeated.
- **Decision:** `status` (`accepted`/`proposed`), `importance?`, `date`, `read_if`, `refs`, `supersedes?`.
- **Learning:** `date`, `read_if`, `refs`.
- **Backlog item:** `created`.

## Importance and decision status

**Importance** says how much rests on a decision, so a reader knows what not to overturn lightly. It is `cornerstone` or `structural`, one spelling each; a decision without the field is local, and writing `local` is refused. `check` refuses any other value, `importance` on a record that is not a decision, and a decision `status` other than `accepted` or `proposed`.

| Importance | What rests on it | Overturning it |
|---|---|---|
| `cornerstone` | the whole project | changes the project's purpose, or an invariant every subsystem assumes |
| `structural` | several units, or one subsystem's shape | means rework across units |
| local (no field) | the reason for one mechanism or value | is one unit's change |

- `dp record decision … --importance <level>` sets importance at creation.
- `dp importance D-… <cornerstone|structural|none>` changes it (`none` makes the decision local). Cornerstones require the owner's consent (see [SKILL.md](../SKILL.md)).
- `dp find` shows each decision hit's importance, and `dp status` ends with the cornerstones by id and title.

## Record and unit creation

Every id is a kind prefix (`U` unit, `D` decision, `L` learning, `B` backlog) plus 80 crypto-random bits in base32 (RFC 4648, 16 chars), e.g. `D-K7Q2M4XWZ3PB5N6R`. Ids are unique without coordination, so parallel branches never collide and an id is never reused. Refer to things by id; names and slugs are only for humans.

A unit or record should take one command, not a command plus a hand edit, and the result still shows in the diff: `dp new` and `dp record` can fill fields and sections and pass the execute gate as they create, and print just the id (`--id`) for scripts (`dp help` lists every flag). Dates are the local calendar day, the day the person working sees.

## JSON contracts (`status --json`)

- `dp status --json` lists the unit tree and every record's title and `read_if`.
- `dp status <unit|record> --json` adds the document's `sections` (an array of `{heading, text}` in document order, template comments removed) and a unit's `## Harvest` items (`{kind, text, done}`).
- `dp status --json --detail` adds `sections` and `## Harvest` items to every entry in the tree, plus every unit's `success_criteria` and `gate` as `status <unit> --json` gives them.
- Units also show `created`, `awaiting` and `awaiting_since`.
- Records show the rest of their front matter fields: `created`, `date`, `status`, `importance`, `priority`, `needs` as strings, and `refs`, `supersedes` as arrays.
- Any unset or empty field is omitted.

## Exit codes

| Exit | Meaning |
|---|---|
| `0` | Success (also `check --staged --hook` and `check-msg` when no work dir exists) |
| `1` | Check failure, refusal, or runtime error |
| `2` | Usage error, missing named root, malformed id, or ambiguous label |
| `3` | No work dir found (empty stdout) |
| `4` | Named unit or record is not active (empty stdout) |

- **No work dir (exit 3):** a command that needs a work dir and finds none exits 3 with nothing on stdout (`check` and `find` too, in a repo with no work dir at all). The commit hooks `check --staged --hook` and `check-msg` stay silent and exit 0 there, so a repo that does not use dev-proc never has a commit blocked. A program scanning many directories (`status --json`) tells "no dev-proc work here" from "dev-proc failed" by exit 3 rather than matching stderr text. A root you named that does not exist (`--root`, `DEV_PROC_ROOT`, `dev-proc.root`) is a failure (exit 2), not "no work here": you asked for it.
- **Not found (exit 4):** a unit or record a command names (an argument, `--parent`, `--from`, `--supersedes`, `close --decision`), by id or label, that is not active exits 4 with nothing on stdout, so a viewer showing a unit can tell one closed meanwhile from dev-proc failing. A malformed id or an ambiguous label is a usage error (exit 2); `dig` and the commit-msg hook are unchanged.
