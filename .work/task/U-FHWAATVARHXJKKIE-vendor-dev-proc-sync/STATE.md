---
phase: finalize
parent: U-72DAK2PC7YHCMNVN
owner:
  - BR
  - agy
created: 2026-12-21
success_criteria:
  - Vendored .agents/skills/dev-proc matches upstream 9e7711e1558c (including references/*.md)
  - Local checks pass (leakcheck, skillcheck, tools/test.janet, site/build.janet, install verification)
  - GitHub CI is green on vendor-dev-proc across all targets
---

# task/vendor-dev-proc-sync

## Purpose
Sync vendored `.agents/skills/dev-proc` from upstream `9e7711e1558c` (including the CLI follow-up features and the `SKILL.md` + `references/*.md` split), update `CHANGELOG.md` and `site/dev-proc.md`, and verify green GitHub CI across all targets.

## Scope
In: `.agents/skills/dev-proc/`, `CHANGELOG.md`, `site/dev-proc.md`.
Out: release tag cuts; local edits to vendored skill files (one-way mirror per `D-RFPRKKRRWYW54RHC`).

## Context & constraints
Public repository: zero private repo names, host paths, usernames, or secrets (`tools/leakcheck` clean).


## Next
Ready to close.

## Evidence
- Vendored `.agents/skills/dev-proc` from upstream `9e7711e1558c` in `838200f` (includes `SKILL.md` core and 5 files under `references/`).
- Local checks passed: `tools/leakcheck/leakcheck.janet all` (0 findings), `tools/skillcheck/skillcheck.janet` (0 problems), `env -i PATH="$PATH" chirp tools/test.janet` (18/18 passed), `site/build.janet` (16 pages, all links resolved), `skills/collect` + `skills/install-skill` (21 files installed; all 5 `references/*.md` readable via `.agents/skills` and `.claude/skills`), and `dp check` (`ok (1 root)`).
- GitHub Actions CI run `50862498633` (`https://github.com/roobie/chirp/actions/runs/50862498633`) passed all jobs (`checks`, reproducible `build` a/b across `linux-x64`, `linux-arm64`, `macos-arm64`, `windows-x64`, `wasm32-wasi`, `compare`, all 4 native `smoke` suites including `dev-proc-install.janet`, and `wasm` site/try-page checks).

## Harvest
- [x] process: none needed.
