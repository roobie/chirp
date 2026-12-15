---
created: 2026-12-15
needs: owner
---

# B-23GYSSNJIBKLEHSG File upstream janet issue: JANET_NO_THREADS gates nothing

## Why
Janet's `JANET_NO_THREADS` gates nothing: threads come from ev, so the flag misleads embedders who set it expecting a build without threads. Found while hardening an embedded Janet host. The owner files upstream issues, not agents.

## Done-when
<!-- Optional. Write one observable outcome per line, starting each with "- ". -->

## Notes
- Check janet-lang/janet issues and PRs first; someone may have raised it already.
- The repo's token cannot file on janet-lang/janet, so BR files it, like the other upstream items.
