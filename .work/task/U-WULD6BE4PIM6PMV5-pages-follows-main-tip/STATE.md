---
phase: execute
parent: U-72DAK2PC7YHCMNVN
owner:
  - BR
  - claude
created: 2026-12-01
success_criteria:
  - pages.yml is triggered only by ci runs and manual runs; a release run starts no pages run
  - README, the chirp-release skill and the decision records say the site follows main's tip only
  - the main channel's SHA256SUMS is served again at https://roobie.github.io/chirp/latest/latest/download/SHA256SUMS
---

# task/pages-follows-main-tip

## Purpose
--channel main 404s: the v0.13.2 release run finished 25h after its commit's CI, triggered pages with no main build, and the deploy replaced the site whole, dropping latest/. BR: a release run must not deploy or touch pages; pages always reflects main's tip.

## Scope
In: TODO
Out: TODO

## Context & constraints
TODO: what is already true, what must stay true, resources available.


## Next
push; watch the ci run of the pushed tip and its pages run, then curl latest/latest/download/SHA256SUMS and run --self-update --check --channel main

## Evidence
<!-- Proof against success_criteria: test runs, commits, measurements. -->
- pages.yml: workflow_run triggers on [ci] only, plan rejects any upstream that is not a green ci push to main, main_build output removed (always on; a release cut's version still gets no tree). actionlint 1.7.12 + shellcheck 0.11.0 clean before and after; tools/test.janet 15/15
- D-2JITFP2OLG7ZO2TL supersedes D-7TDUEHUOFXPTSQCE; D-6NWFV37OBOERI3AF consequence, README and chirp-release skill say the site follows main's tip only

## Harvest
<!-- Candidates found along the way. Finalize promotes or drops every unchecked item:
     - [ ] decision: …   → record decision
     - [ ] learning: …   → record learning
     - [ ] backlog: …    → record backlog
     - [ ] process: …    → retrospective (change the process, or drop it)
-->
- [x] process: (fixed by U-5FIQDXVPQ4CZQKKH, public env names) leakcheck blocked pages.yml for its existing GH_TOKEN names because this host exports GH_TOKEN (L-EGSSVSI3WKR7ORNR); committed with GH_TOKEN unset for the hook. The learning's claim that pages.yml avoids the name is stale

## Log
- 2026-12-01 initialized
- 2026-12-01 phase initialize → execute
- 2026-12-02 cause: release v0.13.2 finished 25h after its commit's CI; its pages run skipped main-build and replaced the site without latest/
