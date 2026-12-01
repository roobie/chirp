---
status: accepted
date: 2026-12-02
read_if:
  - changing what leakcheck flags
  - adding a leakcheck exemption
  - leakcheck flags an env-secret-name
  - passing a GitHub token to a step
refs:
  - tools/leakcheck/leakcheck.janet#build-needles
  - tools/leakcheck/rules.jdn
  - tools/leakcheck/allow.jdn
supersedes:
  - D-54W72MHWZBDDVE4V
---

# D-75VNHO2XPF3U2IQJ Leak check: generic rules and public env names as data, host values read at runtime

## Context
The repo is public. A host-specific detail (a token env var name in AGENTS.md) got committed and only a reviewer noticed. The checker that catches such leaks must not contain host-specific values itself. D-54W72MHWZBDDVE4V flagged the name of every secret-looking env var on the host; on a host that exports gh's `GH_TOKEN`, that blocked any workflow passing `${{ github.token }}` to gh, though there the name only means the run's own token. L-EGSSVSI3WKR7ORNR worked around it by avoiding the name, which did not hold: pages.yml and release.yml need it for `gh api`, and a commit to pages.yml was blocked on 2026-12-01.

## Decision
Generic shapes (home paths, `~/` paths), exemptions and the names public tools define are kept as data in rules.jdn and allow.jdn. This host's own home path, username, hostname and secret-looking env vars (names and values) are read from the environment each time the check runs, except that a name listed in `:public-env-names` is not flagged; its value still is. The check is written in Janet and blocks the commit.

## Why
Hard-coding this host's values would leak them in the checker itself, and would miss other contributors' machines. Reading them at runtime protects every machine without storing anything about any of them. Keeping rules and exemptions as data lets people change them without touching the logic. Janet fits because the project already depends on it, and its PEGs are themselves data, so the rule file needs no regex dialect. The check blocks instead of warning, because once a leak is pushed to a public repo it cannot be taken back.
- **A name is a leak only when it is the host's own choice.** `GH_TOKEN` is read by gh and `GITHUB_TOKEN` is provided by GitHub Actions on every machine, so committing either says nothing about the committer's host; a name like the one that leaked into AGENTS.md is chosen per machine and does. The list is exact names, not a pattern, so a host-chosen name that merely contains `GH_TOKEN` stays flagged.
- **An allow.jdn entry instead:** rejected. An exemption is per path and quotes the name, so allow.jdn would itself be flagged on such a host, every new workflow would need its own entry, and an exemption is for a finding that is acceptable in one place, not for a name that is never host-specific.
- **Unsetting the variable for the commit:** rejected as the fix. It turns the check off for that name on that commit, values included.

## Consequences
On another machine or in CI, only the generic rules apply until that machine's own values are present. Exemptions may quote generic matches, never a real value of this host. Secret values are redacted in the output. Adding a name to `:public-env-names` needs a public tool that defines it; a name only this project or one host uses never goes there.
