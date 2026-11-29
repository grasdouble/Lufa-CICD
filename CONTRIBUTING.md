# Contributing to the catalogue

## Add a composite action

1. Create `actions/<name>/action.yml` with `name`, `description`, any
   `inputs`/`outputs`, and `runs.using: composite`.
2. Explicitly declare `shell` for every `run` step.
3. Add a `README.md` in the same directory documenting prerequisites, inputs,
   outputs, permissions and a versioned remote usage example.
4. Add its directory to `directories` in `.github/dependabot.yml` to track the
   third-party actions it uses.
5. List the component in the root `README.md` catalogue table.
6. Add a private `package.json` named `@grasdouble/cicd-<name>` with version
   `0.0.0`. The `actions/*` workspace glob discovers it automatically.
7. Add a major changeset for its first `1.0.0` release. Use `pnpm changeset` for
   subsequent changes and choose the appropriate bump for each affected action.

## Keep orchestration in consuming projects

The catalogue exposes actions called from `jobs.<job>.steps`. Consumers choose
triggers, runners, matrices, permissions, environments, timeouts and concurrency.
Document those requirements in each action's README. Workflows under `.github/`
validate and release this repository or operate organization automation from
this repository's trusted default branch.

An action runs in the calling project's workspace. Load bundled scripts through
`github.action_path`. To call another catalogue action, use its remote path with
a component-specific version. `uses` references do not accept dynamic expressions
for the version. Document internal dependencies and review major upgrades.

## Conventions

- Write all repository content in English, including documentation, comments
  and examples.
- Use two-space YAML indentation and `kebab-case` file and input names.
- Pin third-party GitHub actions to SHAs with version comments; pin Docker
  actions to explicit versions.
- Pass shell inputs through `env` and quote variables instead of interpolating
  inputs directly into command text.
- Never hardcode secrets; declare required secrets explicitly.
- Any breaking contract change requires a new major version of the affected action.
- Version bumps and release notes come from `.changeset/*.md`, not commit titles.
  Every changed action package needs coverage, including tests and documentation.
- Use descriptive changeset filenames and prefix summaries with a conventional
  type such as `fix:` or `feat:`. Consolidate related entries before adding files.
- Keep runtime code within its action directory. Root-only tooling changes do not
  need an action changeset unless they affect the published action's behavior.

## Validate a change

Install dependencies with pnpm, then run action, publication and Changesets tests:

```sh
pnpm test
pnpm changeset status
```

With [actionlint](https://github.com/rhysd/actionlint) installed:

```sh
actionlint
git diff --check
```

Or with the same image used by CI:

```sh
docker run --rm -v "$PWD:/repo" -w /repo rhysd/actionlint:1.7.12 -color
```

CI uses the local `./actions/lint-workflows` action to validate workflows in the
proposed commit and exercises `./actions/setup-node-pnpm` to check Node.js,
pnpm and token-backed registry configuration. Publication tests mock the GitHub
API; Changesets integration tests version temporary workspaces with the real CLI.
Once checks pass on `main`, the release job publishes merged versions, reconciles
major aliases, and creates or updates the Changesets version PR.

CI installs public production tooling with `pnpm install --prod --frozen-lockfile
--ignore-scripts`; it does not require GitHub Packages access. The private shared
agent package is fetched only when a maintainer explicitly runs `pnpm sync:agents`
(`pnpm dlx`). If that command is invoked in a workflow, grant `packages: read` and
give the calling repository **Read** access under **Manage Actions access** for
`@grasdouble/lufa_config_agents`.

actionlint does not replace an integration test: for a
functional change, call the component from a test project using the SHA of the
pushed branch to check paths, permissions and secrets in the caller's context.

After validation, follow the [release procedure](docs/versioning.md).

## Run the central Dependabot reviewer

`Organization Dependabot reviewer` approves eligible pull requests; it never
merges them. The scheduled run discovers open Dependabot PRs for repositories
opted in through [the registry](scripts/dependabot-repositories.json), with a
token limited to one repository per job. Use **Run workflow** on `main` to
check them immediately.

1. Install `Grasdouble-Dependabot-reviewer` on the enabled repositories. GitHub
   only counts its reviews when the installation has **Contents: Read and
   write**, plus **Pull requests: Read and write**. It also needs **Checks:
   Read-only** and default metadata access. The workflow requests a token
   with **Contents: Read-only** and no bypass. Restrict the installation to
   opted-in repositories because the private key can mint broader tokens.
2. In **Lufa-CICD**, create the Actions environment `dependabot-reviewer` with a
   deployment branch rule for `main` only. Store the app's existing private key
   as its environment secret `DEPENDABOT_REVIEWER_ENV_PRIVATE_KEY`. Remove
   redundant copies of the key from repository or organization Actions secrets;
   the consumer never needs it.
3. Publish the shared merge workflow and protect Lufa-CICD `main` before
   enabling callers. Update an existing ruleset if already present; otherwise
   create [the central ruleset](.github/rulesets/main.yml):

   ```sh
   ruby -rjson -ryaml -e 'puts JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0))))' .github/rulesets/main.yml \
     | gh api --method POST repos/grasdouble/Lufa-CICD/rulesets --input -
   ```

4. Deploy the consumer's thin merge-only caller. It calls
   `grasdouble/Lufa-CICD/.github/workflows/dependabot-merge.yml@main` with
   `contents: write`, `pull-requests: read`, and `checks: read`, but passes no
   secrets. Keep its triggers and post-merge dispatches in the consumer.
   The reusable job checks out the policy at its exact workflow SHA.
5. Add or update the consumer in the registry with its base branch and exact
   required GitHub Actions checks. Match these in the consumer's active ruleset;
   storing a versioned ruleset file does not apply it to GitHub. A missing or
   different ruleset blocks both approval and merging. Set the repository Actions
   variable `DEPENDABOT_REVIEWER_CLIENT_ID` in Lufa-CICD to the app's Client ID.
   No PR number is configured.
6. After all required checks pass on an eligible PR, verify that the app
   approved the current SHA. If GitHub does not count that review, the ruleset
   keeps the PR open. Disable the central workflow to pause new approvals.

The reviewer checks the signed Dependabot commit, the resolved pnpm versions,
branch freshness, required checks and review status via GitHub. It never
checks out dependency branches or runs their code. Additional repositories
require a reviewed workflow change defining their target, protections and
dependency policy, not another copy of the key.

On opted-in repositories, the reviewer adds `Human Review Needed` to an open,
up-to-date Dependabot PR when all required checks pass, a review is still needed,
and the current revision is outside the automatic approval policy. Pending or
failed checks, stale branches, and API failures do not trigger the label.
The reviewer creates the label on first use and removes it when the PR becomes
eligible for automatic approval. The label does not change branch protection or
merge eligibility.

Lufa-Design-System requires `DS Packages CI` and `Playwright Component Tests`
in addition to the `Check-lint` and `validate-changesets` checks used by
Lufa-Core. All four must pass on the same commit.

For direct npm dependencies, stable patches and minors at `1.0.0` and above
qualify; `0.x` only qualifies for stable patches. Every update in a group
must qualify.

The shared merger uses the same update policy and checks GitHub's approval
and merge status for the exact head. Lufa-Core retains its existing option
for a qualifying human approval; the other opted-in repositories require
the app review. Kitia starts with npm only and requires workflow lint,
all three OS checks, and Changesets validation. It uses the published
`dependabot-changeset-v1` to cover private workspace changes without a
release bump.

The Lufa-Design-System GitHub Actions pilot is separate from npm. It only
approves stable patch updates for `github/codeql-action` in `codeql.yml` and
`peter-evans/create-pull-request` in `ds-tools-docusaurus-update-changelog-docs.yml`.
The signed Dependabot commit must be the only commit on top of `main`, and the
only edits may be full SHA replacements on existing allowlisted step `uses:`
lines. Both pins must resolve from the upstream version tags declared in the
commit. All four required checks must pass; there is no `SKIPPED` exception.

## Agent rules

`AGENTS.md` contains a shared block generated from
`@grasdouble/lufa_config_agents`, followed by catalogue-specific rules.
After installing dependencies with pnpm or updating this package, run:

```sh
pnpm sync:agents
```

Edit local rules after the generated block. Changes to shared rules must be made
in the source package, then synchronized here.
