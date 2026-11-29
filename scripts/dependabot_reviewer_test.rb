require 'minitest/autorun'
require 'minitest/mock'
require_relative 'dependabot_reviewer'

class DependabotReviewerTest < Minitest::Test
  def test_reviews_open_dependabot_updates_on_every_page_without_a_configured_number
    reviewer = DependabotReviewer
    repository = 'grasdouble/Lufa-Core'
    pr = {
      'state' => 'open', 'draft' => false, 'user' => { 'login' => 'dependabot[bot]' },
      'base' => { 'ref' => 'main' }, 'head' => {
        'ref' => 'dependabot/npm_and_yarn/example', 'repo' => { 'full_name' => repository }
      }
    }
    pages = [
      [pr.merge('number' => 1, 'draft' => true), pr.merge('number' => 2)],
      [pr.merge('number' => 3, 'user' => { 'login' => 'contributor' }), pr.merge('number' => 4)]
    ]
    gh = lambda do |*args|
      args.last == '--slurp' ? JSON.generate(pages) : JSON.generate(test_rules)
    end
    selected = []
    reviewer.stub(:gh, gh) do
      reviewer.stub(:approve, ->(repo, number, _required_checks) { selected << [repo, number] }) do
        reviewer.run(repository, 'grasdouble-dependabot-reviewer')
      end
    end
    assert_equal [[repository, 2], [repository, 4]], selected
  end

  def test_requires_success_from_the_expected_app_on_the_current_commit
    checks = [check('Check-lint'), check('validate-changesets')]
    required = %w[Check-lint validate-changesets]
    assert DependabotReviewer.checks_passed?(checks, 'head', required)
    refute DependabotReviewer.checks_passed?(checks.take(1), 'head', required)
    refute DependabotReviewer.checks_passed?([checks.first, checks.last.merge('head_sha' => 'old')], 'head', required)
    refute DependabotReviewer.checks_passed?([checks.first, checks.last.merge('conclusion' => 'skipped')], 'head', required)
    refute DependabotReviewer.checks_passed?([checks.first, checks.last.merge('app' => { 'id' => 1 })], 'head', required)
  end

  def test_requires_review_and_exactly_the_supported_strict_checks
    contexts = %w[Check-lint validate-changesets].map { |name| { 'context' => name, 'integration_id' => 15_368 } }
    pr = { 'type' => 'pull_request', 'parameters' => { 'required_approving_review_count' => 1 } }
    ci = { 'type' => 'required_status_checks', 'parameters' => {
      'strict_required_status_checks_policy' => true, 'required_status_checks' => contexts
    } }
    required = %w[Check-lint validate-changesets]
    assert DependabotReviewer.protected?([pr, ci], required)
    refute DependabotReviewer.protected?([ci], required)
    code_owner_rule = { 'type' => 'pull_request', 'parameters' => { 'require_code_owner_review' => true } }
    refute DependabotReviewer.protected?([pr, ci, code_owner_rule], required)
    contexts << { 'context' => 'new-required-check', 'integration_id' => 15_368 }
    refute DependabotReviewer.protected?([pr, ci], required)
  end

  def test_design_system_approval_requires_the_two_additional_ci_results
    required = DependabotReviewer::REPOSITORIES.fetch('grasdouble/Lufa-Design-System').fetch('required_checks')
    common = %w[Check-lint validate-changesets].map { |name| check(name) }
    refute DependabotReviewer.checks_passed?(common, 'head', required)
    common << check('DS Packages CI')
    refute DependabotReviewer.checks_passed?(common, 'head', required)
    assert DependabotReviewer.checks_passed?(common + [check('Playwright Component Tests')], 'head', required)
  end

  def test_importer_versions_do_not_depend_on_parsing_package_registry_urls
    package_entries = <<~YAML
      packages:
        '@grasdouble/tool@1.0.0':
          resolution: {tarball: https://npm.pkg.github.com/download/@grasdouble/tool/1.0.0/snapshot}
    YAML
    assert_equal '1.0.0', DependabotReviewer.direct_versions(lock('tool' => '1.0.0') + package_entries)
                                           .fetch(['packages/app', 'devDependencies', 'tool'])
  end

  def test_leaves_requested_changes_stale_heads_and_duplicate_reviews_alone
    review = { 'state' => 'APPROVED', 'author' => { 'id' => 'BOT_kgDOFZnlZg' }, 'commit' => { 'oid' => 'head' } }
    pr = { 'headRefOid' => 'head', 'reviewDecision' => 'REVIEW_REQUIRED', 'mergeStateStatus' => 'BLOCKED',
           'latestOpinionatedReviews' => { 'nodes' => [], 'pageInfo' => { 'hasNextPage' => false } } }
    assert DependabotReviewer.needs_approval?(pr, 'head')
    refute DependabotReviewer.needs_approval?(pr, 'old')
    refute DependabotReviewer.needs_approval?(pr.merge('reviewDecision' => 'CHANGES_REQUESTED'), 'head')
    pr['latestOpinionatedReviews']['nodes'] << review
    refute DependabotReviewer.needs_approval?(pr, 'head')
    review['commit']['oid'] = 'old'
    assert DependabotReviewer.needs_approval?(pr, 'head')
  end

  def test_uses_resolved_versions_and_rejects_an_unlisted_or_major_update
    updates = [{ 'dependency-name' => 'tool', 'dependency-type' => 'direct:development', 'dependency-version' => '4.2.3' }]
    before = lock('tool' => '4.1.17(peer@1.0.0)', 'other' => '1.2.3')
    assert DependabotReviewer.eligible_versions?(updates, before, lock('tool' => '4.3.5', 'other' => '1.2.3'))
    refute DependabotReviewer.eligible_versions?(updates, before, lock('tool' => '5.0.0', 'other' => '1.2.3'))
    refute DependabotReviewer.eligible_versions?(updates, before, lock('tool' => '4.3.5', 'other' => '1.2.4'))
  end

  def test_grouped_updates_accept_a_zero_major_patch_but_not_a_minor_or_prerelease
    updates = %w[tool other].map { |name| { 'dependency-name' => name, 'dependency-type' => 'direct:development' } }
    before = lock('tool' => '0.5.7', 'other' => '1.2.3')
    assert DependabotReviewer.eligible_versions?(updates, before, lock('tool' => '0.5.8', 'other' => '1.3.0'))
    %w[0.6.0 0.5.8-rc.1].each do |version|
      refute DependabotReviewer.eligible_versions?(updates, before, lock('tool' => version, 'other' => '1.3.0'))
    end
  end

  def test_accepts_only_the_generated_changeset_as_a_followup
    update = { 'sha' => 'update', 'author' => { 'login' => 'dependabot[bot]' }, 'parents' => [{ 'sha' => 'base' }],
               'commit' => { 'verification' => { 'verified' => true } },
               'files' => [{ 'filename' => 'pnpm-lock.yaml', 'status' => 'modified' }] }
    changeset = { 'sha' => 'head', 'author' => { 'login' => 'github-actions[bot]' }, 'parents' => [{ 'sha' => 'update' }],
                  'files' => [{ 'filename' => '.changeset/dependabot-pr-326.md', 'status' => 'added' }] }
    assert DependabotReviewer.dependency_commit([update, changeset], 'base', 'head', 326, 2)
    refute DependabotReviewer.dependency_commit([update, changeset], 'base', 'head', 325, 2)
    refute DependabotReviewer.dependency_commit([update, changeset], 'old', 'head', 326, 2)
    refute DependabotReviewer.dependency_commit([update, changeset], 'base', 'head', 326, 3)
  end

  def test_requires_both_generated_files_only_for_an_opted_in_mixed_workspace_update
    files = %w[pnpm-lock.yaml terminal/package.json web/package.json].map do |name|
      { 'filename' => name, 'status' => 'modified' }
    end
    update = { 'sha' => 'update', 'author' => { 'login' => 'dependabot[bot]' }, 'parents' => [{ 'sha' => 'base' }],
               'commit' => { 'verification' => { 'verified' => true } }, 'files' => files }
    patch = { 'filename' => '.changeset/dependabot-pr-30.md', 'status' => 'added' }
    no_bump = { 'filename' => '.changeset/dependabot-pr-30-no-bump.md', 'status' => 'added' }
    changeset = { 'sha' => 'head', 'author' => { 'login' => 'github-actions[bot]' }, 'parents' => [{ 'sha' => 'update' }],
                  'files' => [no_bump, patch] }
    options = { extra_manifests: %w[terminal/package.json web/package.json], no_bump_manifests: ['web/package.json'] }
    reviewer = DependabotReviewer
    assert_equal update, reviewer.dependency_commit([update, changeset], 'base', 'head', 30, 5, **options)
    refute reviewer.dependency_commit([update, changeset], 'base', 'head', 30, 5, extra_manifests: options[:extra_manifests])
    refute reviewer.dependency_commit([update, changeset.merge('files' => [patch])], 'base', 'head', 30, 4, **options)
    refute reviewer.dependency_commit([update, changeset.merge('files' => [patch, no_bump.merge('status' => 'modified')])],
                                     'base', 'head', 30, 5, **options)

    private_only = update.merge('files' => files.reject { |file| file['filename'] == 'terminal/package.json' })
    assert_equal private_only, reviewer.dependency_commit([private_only, changeset.merge('files' => [patch])],
                                                           'base', 'head', 30, 3, **options)
    refute reviewer.dependency_commit([private_only, changeset], 'base', 'head', 30, 4, **options)
  end

  def test_workflow_patch_requires_both_pins_to_match_official_release_tags
    assert action_patch?
    refute action_patch?(old_tag: 'c' * 40)
    refute action_patch?(new_tag: 'c' * 40)
    refute action_patch?(new_tag: nil)
    refute action_patch?(version: '4.40.0')
    refute action_patch?(version: '5.0.0')
    refute action_patch?(version: '4.39.5-rc.1')
  end

  def test_workflow_patch_changes_only_existing_allowlisted_step_uses
    refute action_patch?(after: workflow_pin('b').sub('codeql-action/init', 'codeql-action/analyze'))
    refute action_patch?(after: workflow_pin('b').sub('contents: read', 'contents: write'))
    refute action_patch?(after: workflow_pin('b').sub('on: [push]', 'on: [pull_request_target]'))
    refute action_patch?(after: "#{workflow_pin('b')}\n      - run: echo added\n")
    refute action_patch?(file: '.github/workflows/other.yml')

    before = workflow_pin('a').sub('- uses:', "- run: |\n          uses:")
    refute action_patch?(before: before, after: before.sub('a' * 40, 'b' * 40))
  end

  def test_workflow_patch_requires_one_signed_dependabot_commit_on_current_main
    refute action_patch?(parent: 'previous-base')
    refute action_patch?(verified: false)
    refute action_patch?(author: 'github-actions[bot]')
    refute action_patch?(followup: true)
  end

  def test_actions_pilot_is_enabled_only_for_design_system
    ['grasdouble/Lufa-Core', 'grasdouble/Kitia', 'grasdouble/Lufa-Design-System'].each do |repo|
      pr = {
        'state' => 'open', 'draft' => false, 'user' => { 'login' => 'dependabot[bot]' },
        'base' => { 'ref' => 'main' },
        'head' => { 'ref' => 'dependabot/github_actions/patch', 'repo' => { 'full_name' => repo } }
      }
      assert_equal repo == 'grasdouble/Lufa-Design-System', DependabotReviewer.target?(pr, repo)
    end
  end

  private

  def workflow_pin(hex)
    <<~YAML
      on: [push]
      permissions:
        contents: read
      jobs:
        codeql:
          runs-on: ubuntu-latest
          steps:
            - uses: github/codeql-action/init@#{hex * 40} # v4
    YAML
  end

  def action_patch?(before: workflow_pin('a'), after: workflow_pin('b'), file: '.github/workflows/codeql.yml',
                    version: '4.39.5', old_tag: 'a' * 40, new_tag: 'b' * 40,
                    author: 'dependabot[bot]', parent: 'base', verified: true, followup: false)
    commit = {
      'sha' => 'head', 'author' => { 'login' => author }, 'parents' => [{ 'sha' => parent }],
      'commit' => {
        'verification' => { 'verified' => verified },
        'message' => "Actions update\n\nUpdates `github/codeql-action/init` from 4.39.3 to #{version}\n"
      },
      'files' => [{ 'filename' => file, 'status' => 'modified' }]
    }
    commits = followup ? [commit, { 'sha' => 'automation' }] : [commit]
    load_workflow = ->(path, ref) { { [file, 'base'] => before, [file, 'head'] => after }.fetch([path, ref]) }
    tags = { ['github/codeql-action', '4.39.3'] => old_tag, ['github/codeql-action', version] => new_tag }
    allowlist = DependabotReviewer::REPOSITORIES.fetch('grasdouble/Lufa-Design-System').fetch('actions')
    DependabotActions.eligible?(commits, 'base', followup ? 'automation' : 'head', 1, allowlist: allowlist,
                                load_workflow: load_workflow, tag_sha: ->(repo, tag) { tags.fetch([repo, tag], nil) })
  end

  def test_rules
    checks = %w[Check-lint validate-changesets].map { |name| { 'context' => name, 'integration_id' => 15_368 } }
    [
      { 'type' => 'pull_request', 'parameters' => { 'required_approving_review_count' => 1 } },
      { 'type' => 'required_status_checks', 'parameters' => {
        'strict_required_status_checks_policy' => true, 'required_status_checks' => checks
      } }
    ]
  end

  def check(name)
    { 'name' => name, 'app' => { 'id' => 15_368 }, 'head_sha' => 'head', 'status' => 'completed', 'conclusion' => 'success' }
  end

  def lock(dependencies)
    YAML.dump('importers' => { '.' => { 'packageManagerDependencies' => {} } }) +
      YAML.dump('importers' => { 'packages/app' => { 'devDependencies' => dependencies.transform_values { |version| { 'version' => version } } } })
  end
end
