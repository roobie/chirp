---
phase: finalize
parent: U-72DAK2PC7YHCMNVN
owner:
  - BR
  - claude
created: 2026-12-21
success_criteria:
  - .agents/skills/dev-proc matches upstream commit ae8e97d4ed77 via vendor-dev-proc
  - leakcheck (staged and all, normal and env -i), skillcheck, env -i chirp tools/test.janet, dev-proc check, and site build/check all pass
  - chirp-release SKILL.md, site/dev-proc.md, and CHANGELOG.md reflect the updated dev-proc workflow
  - CI on GitHub passes across all build, compare, smoke, wasm, and checks jobs
---

# task/vendor-dev-proc-sync

## Purpose
Sync the vendored dev-proc skill from upstream commit ae8e97d4ed77 and update chirp's own release skill, site page, and changelog to match.

## Scope
In: sync `.agents/skills/dev-proc` from upstream `ae8e97d4ed77` via `vendor-dev-proc`; update `.agents/skills/chirp-release/SKILL.md`, `site/dev-proc.md`, and `CHANGELOG.md` to match the updated dev-proc workflow.
Out: edits to `.agents/skills/dev-proc` inside this repo (one-way vendored per D-RFPRKKRRWYW54RHC); cutting a release.

## Context & constraints
D-RFPRKKRRWYW54RHC makes `.agents/skills/dev-proc` a one-way mirror whose commit names the upstream commit its tree matches. Public-repo checks (`leakcheck`, `skillcheck`, `env -i chirp tools/test.janet`, `site/build.janet`, and full 5-target CI) must all pass.

## Next

## Evidence
- Synced `.agents/skills/dev-proc` via `vendor-dev-proc` (`vendored dev-proc from upstream ae8e97d4ed77`).
- `chirp tools/leakcheck/leakcheck.janet staged`, `all`, and `env -i PATH="$PATH" chirp tools/leakcheck/leakcheck.janet all`: 0 findings.
- `chirp tools/skillcheck/skillcheck.janet`: ok; `dev-proc check` and `DEV_PROC_STRICT=1 dev-proc check --staged --hook`: `ok (1 root)`.
- `env -i PATH="$PATH" chirp tools/test.janet`: all 18 suites passed in 64.9s (`dev-proc.test.janet` 41.0s, `save.test.janet` 64.9s).
- `chirp site/build.janet` rendered 16 pages; `site/check.janet` reported 0 page/link/ID errors; `skills/collect` collected 16 shipped files and `skill-script` resolved `scripts/dev-proc.janet`.
- GitHub CI run `50772258844` on `vendor-dev-proc` (`2739557`): green across all 18 jobs (`checks` on pinned `chirp 0.13.2`, all 5 targets × 2 reproducible builds, `compare`, `smoke` on linux-x64/linux-arm64/macos-arm64/windows-x64, and `wasm` + site check).

## Harvest
<!-- Candidates found along the way. Finalize promotes or drops every unchecked item:
     - [ ] decision: …   → record decision
     - [ ] learning: …   → record learning
     - [ ] backlog: …    → record backlog
     - [ ] process: …    → retrospective (change the process, or drop it)
-->
