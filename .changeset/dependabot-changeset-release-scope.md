---
"@grasdouble/cicd-dependabot-changeset": minor
---

feat: allow Dependabot Changesets to bump only selected workspace packages and use repository-specific description formatting.

Generate a companion no-bump Changeset when a pull request affects both release and non-release workspaces, so coverage passes without bumping private packages.
