# @grasdouble/cicd-check-changesets

## 1.1.6

### Patch Changes

- 7099037: fix: require coverage for both packages when a file moves from one to another.

## 1.1.5

### Patch Changes

- 6a0fd51: style: apply the catalogue lint and format rules, and test the setup action with the root Node.js version file.

## 1.1.4

### Patch Changes

- 636d526: fix: fail on unreadable Changesets instead of treating them as empty declarations that cover every package, and limit `none` entries to the packages they name.

## 1.1.3

### Patch Changes

- 337a70d: fix: allow callers to skip Changeset coverage checks with successful empty outputs

## 1.1.2

### Patch Changes

- 1019f8d: fix: ignore root-package changes in workspace mode.

## 1.1.1

### Patch Changes

- 53cdfe8: fix: support simple projects and workspace monorepos in changeset checks.

## 1.1.0

### Minor Changes

- 9b69a18: feat: allow consumers to ignore selected changed paths during Changeset coverage checks

## 1.0.0

### Major Changes

- 8bf8102: feat: add a reusable action to validate Changeset coverage for changed pnpm workspace packages.
