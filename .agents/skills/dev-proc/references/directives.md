# Owner Directives Channel, States, Application, and Recovery

**When to read:** Before setting up the directives channel, interpreting directive states, applying directives with `dp apply`, or recovering `applied-unfinished` or `applied-uncommitted` directives.

## Channel configuration and security

The owner's orders (a phase change, a note, a priority, a drop, a hold, a release) arrive in one shared file that dert appends to and dev-proc only reads.

```sh
git config --global dev-proc.directives <file>
dp directives [--all] [--json]
dp apply <O-…>
```

- Only the global git config counts, so a clone cannot choose what dev-proc reads. `--directives` and `DEV_PROC_DIRECTIVES` override it (`status` then names the channel and where it came from, so a pinned one is never silent).
- Unset means no channel: `status` says nothing and `directives` exits nonzero.
- A bare repo has no main work tree to apply anything in, so its channel is a problem line.
- Either coding user can write the file, so it is read only after its path passes a walk from `/` (folders root's or the owner's and closed to group and others unless sticky; the file the owner's, in its folder's group, mode `0660`; a failure is a problem line in `status` and `check` that names the owner's setup step) and under a byte cap.
- Each line is checked: a torn, malformed, wrong-typed, over-long, duplicate or early-lifecycle line is skipped and counted. `by` is a claim, never proof, and note text is printed escaped.

## Directive states and marks

`dp directives [--all] [--json]` lists what waits on someone, and `dp status` counts it (counting `elsewhere` apart from the rest). Both `dp status --json` and `dp directives --json` give each directive a `state` field using the JSON values below:

| Human state | JSON `state` | Meaning |
|---|---|---|
| `pending` | `pending` | Ready to apply in the main work tree |
| `pending (main checkout)` | `pending-main` | Pending, but current checkout is a linked worktree |
| `applied` | `applied` | Applied and recorded |
| `applied, not committed` | `applied-uncommitted` | Written in working tree (team root), awaiting commit |
| `applied, not finished` | `applied-unfinished` | Marked drop not yet moved to `closed/backlog/` |
| `superseded` | `superseded` | Replaced by a later directive |
| `orphaned` | `orphaned` | The directive's designated checkout is no longer a git checkout |
| `elsewhere` | `elsewhere` | Waits on another checkout (including another clone of the same repository) |
| `stale` | `stale` | Target changed since directive was issued |
| `blocked` | `blocked` | Blocked by a gate or precondition |
| `withdrawn` | `withdrawn` | Withdrawn by the owner |
| `unknown` | `unknown` | Target is inactive in a root without team-repo history and `closed/` could not be fully read, so dev-proc cannot tell whether its mark is there |

An applied directive carries a `Directive: O-…` trailer in its commit, or where there is no team-repo history an `owner (O-…):` line in the document's `## Notes` (or legacy `## Log`). `dp trailers` prints the trailer for applied directives whose marked change is staged, `check-msg` accepts it, and `dp dig O-…` finds it.

## Applying directives (`dp apply <O-…>`)

`dp apply <O-…>` makes the owner's change with the same transforms as `phase`, `priority`, `note`, `hold`, `release` and `drop`, so the owner's order and an agent's own command cannot drift apart. It writes the change and its mark, a whole line `owner (O-…): <what changed>` in the target's `## Notes` (created on demand; legacy `## Log` marks stay recognised), in one temp-file replacement of one document: a crash mid-write cannot leave a truncated file or either half alone, and a second apply, from another session or a retry, sees the mark and refuses.

What happens next depends on the root:

- **Team root:** `apply` stages only the target's path and prints the `Work:` and `Directive: O-…` lines to commit with (a backlog item has no unit of its own, so `Work:` names the root unit, as drive's backlog edits do); it never commits, so make one commit per directive. A drop in a team root is a deletion with no document to hold a mark, so its trailer is the mark; an item not as committed is refused, as the deletion would lose it.
- **Saved out-of-band root:** `apply` writes the change and mark (for a drop, marks and moves the item to `closed/backlog/`) and dev-proc commits the change itself in that root's repo; nothing in the code repo is staged and no trailers print.
- **Out-of-band root not saved by dev-proc (manually committed or no-history/git-ignored):** `apply` writes the change and mark without staging or auto-saving, and prints no trailers; a drop appends its mark and moves the item to `closed/backlog/` (a crash in between reads `applied, not finished` / `applied-unfinished`, which `apply` completes). Commit the change by hand in the out-of-band root's own repo if it has one; nothing to commit if it has no history.

## Refusals and recovery

- `apply` acts only on a `pending` directive (or completes an `applied-unfinished` drop), and only in the checkout's main work tree.
- A linked worktree, another clone, a `stale`, `superseded`, `withdrawn`, `orphaned`, `blocked` or `unknown` directive, or one already applied is refused with its state and why; the owner's move is to withdraw it or issue it again.
- An `applied-uncommitted` directive is refused too, but prints the trailers to commit with.
- A `note` directive is an instruction: its mark records it, and acting on it is ordinary work on the unit within its scope.
