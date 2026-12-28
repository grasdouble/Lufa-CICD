---
"@grasdouble/cicd-check-changesets": patch
---

fix: fail on unreadable Changesets instead of treating them as empty declarations that cover every package, and limit `none` entries to the packages they name.
