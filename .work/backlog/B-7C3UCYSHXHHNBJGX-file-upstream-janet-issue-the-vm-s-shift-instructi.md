---
created: 2026-12-15
needs: owner
---

# B-7C3UCYSHXHHNBJGX File upstream janet issue: the VM's shift instructions do not check the shift amount

## Why
Janet's VM does not check the shift amount of its shift instructions (src/core/vm.c:866-878 at 53ca988e): plain source such as `(blshift 1 100)` shifts a 64-bit value by more than 63 bits, which is undefined behaviour that UBSan reports. Found while hardening an embedded Janet host. The owner files upstream issues, not agents.

## Done-when
<!-- Optional. Write one observable outcome per line, starting each with "- ". -->

## Notes
- Check janet-lang/janet issues and PRs first; someone may have raised it already.
- The repo's token cannot file on janet-lang/janet, so BR files it, like the other upstream items.
