# @grasdouble/cicd-dependabot-changeset

## 1.2.2

### Patch Changes

- 6a0fd51: style: apply the catalogue lint and format rules, and test the setup action with the root Node.js version file.

## 1.2.1

### Patch Changes

- fix: generate a companion no-bump Changeset for mixed release and non-release workspace updates.
  
  This preserves Changeset coverage without bumping private packages.

## 1.2.0

### Minor Changes

- e8ed087: feat: allow Dependabot Changesets to bump only selected workspace packages and use repository-specific description formatting.

## 1.1.1

### Patch Changes

- d764a76: fix: allow Dependabot to rebase over generated Changeset commits.

## 1.1.0

### Minor Changes

- 8ce877a: feat: generate Changesets when Dependabot updates composite action metadata

## 1.0.0

### Major Changes

- 1590302: feat: add an idempotent action to generate and push Dependabot Changesets.
