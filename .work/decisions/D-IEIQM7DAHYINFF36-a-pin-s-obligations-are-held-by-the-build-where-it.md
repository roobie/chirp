---
status: accepted
date: 2026-12-01
read_if:
  - moving a pin or adding a bundled component
  - adding a workaround for upstream code (a patch, a mirrored copy, a version number)
  - tempted to add a checklist step for something the build could check
refs:
  - tools/build/config.jdn
  - tools/build/build.janet
  - .agents/skills/chirp-pins/SKILL.md
---

# D-IEIQM7DAHYINFF36 A pin's obligations are held by the build where it can; the chirp-pins skill lists only the rest

## Context
The 2026-11-24 maintainability review found what a pin bump owes scattered over comments and records: versions written in up to five places, mirrored upstream code with only a "compare when the pin moves" comment, patches as calls in build.janet, and two silent gaps when adding a component (a missing notice, an unlisted smoke check).

## Decision
Where the build or a test can hold an obligation, it does, as data the build consumes: version defines in natives.jdn resolve from the pin's :tag; :mirrors in config.jdn records the sha256 of each mirrored upstream form or file and stops the build on a change; :patches records each patch with the backlog item that retires it; a linked pin with no :notices entry stops the build; smoke runs every check beside its driver; repo-owned C compiles with -Werror. The chirp-pins skill holds the procedure and names, per step, the guard that catches it or marks it by hand.

## Why
A checklist alone is a longer thing to remember, which was the review's complaint. A separate file of workarounds would drift from the backlog and records. Generating README and help text from pins.jdn was more machinery than dropping the numbers. The proof bump (jsec to v0.2.0-interim1, by an agent that had not written the skill) was stopped by the patch guard at the first build and produced five corrections, all to the by-hand parts.

## Consequences
A new kind of workaround gets a guard in build.janet or a test, or a by-hand step in the skill, not a comment. Editing config.jdn or natives.jdn must not move binary hashes when the flags are unchanged. Left by hand: a pin's :tag and :commit agreeing (backlog), a changed license, help text describing changed behaviour, a reconstructed notice when upstream adds a license file.
