# Onboard a repository to Dependabot auto-merge

Use this checklist to onboard a `grasdouble` repository. The central reviewer
approves eligible PRs; a workflow in the consumer repository performs the
merge. Installation of the GitHub App alone does not opt a repository in.

## 1. Configure the consumer repository

Start with direct npm dependencies managed by pnpm. Commit `pnpm-lock.yaml`,
declare pnpm in the root `package.json` `packageManager` field, and make sure
GitHub Actions can use the Lufa-CICD catalogue. See the
[website's Dependabot config](https://github.com/grasdouble/sebastien-lemouillour.fr/blob/main/.github/dependabot.yml)
for npm version updates and grouping. The policy accepts stable patches and
minors at `1.0.0` and above, and only stable patches on `0.x`. Every update in a
group must qualify. GitHub Actions updates require a separate opt-in and an
explicit allowlist; leave them manual during npm onboarding.

Choose the PR checks that must pass before a dependency update can merge. Use
the **job check names shown on the PR**, including matrix suffixes, not the
workflow names. Run the checks on Dependabot PRs as well as ordinary PRs. Use
`GITHUB_TOKEN` with `packages: read` for GitHub Packages, and grant the consumer
read access in each package's Actions settings when needed. A missing, pending,
failed, or skipped check is not a success for this automation.

### Changesets, if required

Adapt [Kitia's Changeset workflow](https://github.com/grasdouble/Kitia/blob/main/.github/workflows/global-tools-dependabot-changeset.yml)
and use the published [`dependabot-changeset-v1`](../actions/dependabot-changeset/README.md).
Restrict the job to same-repository Dependabot npm PRs and trigger it on
`opened`, `synchronize`, and `reopened`. Expose `LUFA_CI_SECRET_DEPENDABOT` in
**Settings → Secrets and variables → Dependabot**, either directly or through an
organization secret that includes the consumer. Its token needs **Contents:
Read and write** on this repository to push to the PR branch. This is not the
reviewer App key. If the generator receives a token but the push returns `403`,
check the token's repository access, permissions, and organization approval.

The reviewer accepts one signed Dependabot commit on the current base and, if
present, one bot-generated Changeset commit. Specifiers other than plain semver
ranges (such as `npm:` aliases or URLs) and packages from other registries need
human review; see the
[reviewer checks](../CONTRIBUTING.md#run-the-central-dependabot-reviewer).
Do not push unrelated generated
files or manual changes onto branches intended for auto-merge. Use
`release-packages` if only selected workspaces should receive version bumps;
Kitia's web workspace is an example. Generated commits include `[dependabot skip]`
so Dependabot can replace them on rebase; never add that marker to manual work
that must be preserved.

### Merge workflow

Copy the [website's merge caller](https://github.com/grasdouble/sebastien-lemouillour.fr/blob/main/.github/workflows/global-tools-dependabot-merge.yml)
and [review signal](https://github.com/grasdouble/sebastien-lemouillour.fr/blob/main/.github/workflows/global-tools-dependabot-review.yml).
Adapt the repository and target branch in the event guards. The caller uses
`grasdouble/Lufa-CICD/.github/workflows/dependabot-merge.yml@main` with
`contents: write`, `pull-requests: read`, and `checks: read`. It passes no
secrets. The `@main` reference is deliberate: the workflow reads the merge
script and the repository registry at its own revision, so a pinned SHA would
freeze the policy until every consumer updates it. Changes to `main` therefore
reach consumers immediately and rely on its
[ruleset](../.github/rulesets/README.md). Keep the trusted `workflow_run`
filters, a manual trigger, and a scheduled run to reconcile approvals that the
event trigger missed.

The merge uses `GITHUB_TOKEN`, so its push does not start normal push workflows.
If the consumer relies on a push-triggered release or CI workflow, explicitly
dispatch it on the target branch only when the reusable merge returns a nonempty
`merged-sha`. The dispatch job needs `actions: write` and the downstream
workflow must support `workflow_dispatch`. Do not add production deployment
dispatches unless the repository already intends to automate them.

## 2. Register the consumer in Lufa-CICD

Make sure the existing `Grasdouble-Dependabot-reviewer` installation includes the
repository. Do not create a new app or copy its private key. See the
[central setup](../CONTRIBUTING.md#run-the-central-dependabot-reviewer) for app
permissions and environment secrets.

Add an entry keyed by full repository name to
[`scripts/dependabot-repositories.json`](../scripts/dependabot-repositories.json).
For example, this is the website's policy:

```json
{
  "grasdouble/sebastien-lemouillour.fr": {
    "branch": "main",
    "required_checks": ["Check-lint", "Check-test", "validate-changesets"],
    "fresh_reviews": true
  }
}
```

Replace the check names with the exact contexts chosen in step 1. Use
`extra_manifests` for workspace manifests outside `packages/` and
`no_bump_manifests` for private workspaces using the mixed-release Changeset
format. See the Kitia entry for both. Omit `actions` for an npm-only rollout.

## 3. Apply branch protection and test the rollout

1. Version the consumer rules in `.github/rulesets/main.yml` using the
   [website ruleset](https://github.com/grasdouble/sebastien-lemouillour.fr/blob/main/.github/rulesets/main.yml)
   as a reference. Preserve existing protections and bypass policy. Require at
   least one approval after the last push, dismiss stale approvals, require
   resolved threads, and allow squash merges. Require the **same set** of
   checks as the registry, from GitHub Actions (`integration_id: 15368`), with
   strict status checks. Do not give the reviewer a bypass. If the branch
   requires `CODEOWNERS` approval, stop: the current reviewer will not onboard
   it. Do not remove that protection to enable auto-merge.
2. Merge the registry entry in Lufa-CICD, then merge the consumer workflows.
   If the live rules already match, the reviewer can start as soon as the
   registry entry lands. Otherwise, apply the versioned rules in the consumer's
   **Settings → Rules → Rulesets** once its checks are available. Update the
   existing ruleset if present; otherwise create one. Committing the YAML does
   not apply it. Verify the effective rules, including inherited rules.
3. Pick an eligible Dependabot PR that is up to date and wait for every required
   check to pass on its latest commit. Run **Organization Dependabot reviewer**
   on Lufa-CICD `main`. Confirm GitHub counts the App's approval on that commit,
   the consumer merges it, and any expected follow-up workflow starts. A
   successful reviewer run alone does not mean a PR was approved. If no eligible
   update is available, keep the ruleset and wait for the next candidate.

A green, up-to-date PR outside the policy can receive `Human Review Needed`.
When the reviewer adds the label, it posts a comment explaining which policy
check blocked automatic approval and which commit it evaluated. The label is
not an approval.

For an old branch blocked by a legacy generated commit, use
[`@dependabot recreate`](https://docs.github.com/en/code-security/reference/supply-chain-security/dependabot-pull-request-comment-commands)
only after checking that it contains no manual work to preserve. Dependabot can
close the PR instead if it no longer finds an applicable update.

To pause the rollout, disable `Global:Tools:Dependabot:merge` in the consumer.
Remove its registry entry to stop central review and labeling for that
repository; leave the branch ruleset in place.
