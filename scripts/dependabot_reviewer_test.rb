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
    assert_nil DependabotReviewer.version_rejection(updates, before, lock('tool' => '4.3.5', 'other' => '1.2.3'))
    assert_match(/major version/, DependabotReviewer.version_rejection(updates, before, lock('tool' => '5.0.0', 'other' => '1.2.3')))
    assert_match(/do not match/, DependabotReviewer.version_rejection(updates, before, lock('tool' => '4.3.5', 'other' => '1.2.4')))
  end

  def test_grouped_updates_accept_a_zero_major_patch_but_not_a_minor_or_prerelease
    updates = %w[tool other].map { |name| { 'dependency-name' => name, 'dependency-type' => 'direct:development' } }
    before = lock('tool' => '0.5.7', 'other' => '1.2.3')
    assert_nil DependabotReviewer.version_rejection(updates, before, lock('tool' => '0.5.8', 'other' => '1.3.0'))
    %w[0.6.0 0.5.8-rc.1].each do |version|
      assert DependabotReviewer.version_rejection(updates, before, lock('tool' => version, 'other' => '1.3.0'))
    end
  end

  def test_rejects_a_forged_author_on_a_commit_github_did_not_create
    commit = { 'sha' => 'head', 'author' => { 'login' => 'dependabot[bot]' }, 'committer' => { 'login' => 'contributor' },
               'parents' => [{ 'sha' => 'base' }], 'commit' => { 'verification' => { 'verified' => true } },
               'files' => [{ 'filename' => 'pnpm-lock.yaml', 'status' => 'modified' }] }
    assert_match(/verified, signed Dependabot commit/,
                 DependabotReviewer.dependency_commit_rejection([commit], 'base', 'head', 1, 1))
    refute action_patch?(committer: 'contributor')
  end

  def test_manifest_updates_may_only_change_existing_version_ranges
    manifest = {
      'name' => 'app', 'scripts' => { 'build' => 'vite build' },
      'dependencies' => { 'tool' => '^1.2.0' }, 'peerDependencies' => { 'react' => '>=18.0.0 || ^19' }
    }
    rejection = lambda do |changes|
      DependabotReviewer.manifest_rejection('package.json', JSON.generate(manifest), JSON.generate(manifest.merge(changes)))
    end

    assert_nil rejection.call('dependencies' => { 'tool' => '^1.3.0' }, 'peerDependencies' => { 'react' => '^18 || ^19.1' })
    [
      { 'scripts' => { 'build' => 'vite build', 'postinstall' => 'curl evil' } },
      { 'dependencies' => { 'tool' => '^1.3.0', 'extra' => '1.0.0' } },
      { 'dependencies' => { 'tool' => 'https://evil.example/tool.tgz' } },
      { 'dependencies' => { 'tool' => 'npm:evil@1.3.0' } },
      { 'devDependencies' => { 'extra' => '1.0.0' } },
      { 'pnpm' => { 'overrides' => { 'tool' => '9.9.9' } } }
    ].each { |changes| assert rejection.call(changes), changes.inspect }
    assert DependabotReviewer.manifest_rejection('package.json', JSON.generate(manifest), '{')
  end

  def test_lockfile_updates_keep_existing_resolutions_and_add_only_registry_packages
    private_url = 'https://npm.pkg.github.com/download/@grasdouble/tool'
    kept = { 'kept@1.0.0' => '{integrity: sha512-aaa}' }
    rejection = lambda do |added|
      DependabotReviewer.resolution_rejection(packages_lock(kept), packages_lock(kept.merge(added)))
    end

    assert_nil rejection.call('tool@1.0.1' => '{integrity: sha512-bbb}')
    assert_nil rejection.call("'@grasdouble/tool@1.0.1'" => "{integrity: sha512-bbb, tarball: #{private_url}/1.0.1/abc123}")
    [
      { 'kept@1.0.0' => '{integrity: sha512-changed}' },
      { 'kept@1.0.0' => '{integrity: sha512-aaa, tarball: https://evil.example/kept.tgz}' },
      { 'tool@1.0.1' => '{integrity: sha512-bbb, tarball: https://registry.npmjs.org/evil/-/evil-1.0.0.tgz}' },
      { "'@grasdouble/tool@1.0.1'" => "{integrity: sha512-bbb, tarball: #{private_url}/9.9.9/abc123}" },
      { "'@grasdouble/tool@1.0.1'" => "{tarball: #{private_url}/1.0.1/abc123}" },
      { 'tool@https://evil.example/tool.tgz' => '{integrity: sha512-bbb}' },
      { 'tool@1.0.1' => '{type: git, repo: https://evil.example/tool.git, commit: abc}' }
    ].each { |added| assert rejection.call(added), added.inspect }
  end

  def test_lockfile_resolutions_are_read_as_yaml_across_documents_and_styles
    base = packages_lock('kept@1.0.0' => '{integrity: sha512-aaa}')
    block_style = "---\npackages:\n  kept@1.0.0:\n    \"resolution\":\n      integrity: sha512-changed\n"
    assert DependabotReviewer.resolution_rejection(base, base + block_style)
    assert DependabotReviewer.resolution_rejection(base, "packages: [unclosed\n")

    duplicated = packages_lock('kept@1.0.0' => '{integrity: sha512-changed}') + "\n  kept@1.0.0:\n    resolution: {integrity: sha512-aaa}\n"
    assert DependabotReviewer.resolution_rejection(base, duplicated)
  end

  def test_accepts_only_the_generated_changeset_as_a_followup
    update = { 'sha' => 'update', 'author' => { 'login' => 'dependabot[bot]' }, 'committer' => { 'login' => 'web-flow' },
               'parents' => [{ 'sha' => 'base' }],
               'commit' => { 'verification' => { 'verified' => true } },
               'files' => [{ 'filename' => 'pnpm-lock.yaml', 'status' => 'modified' }] }
    changeset = { 'sha' => 'head', 'author' => { 'login' => 'github-actions[bot]' }, 'parents' => [{ 'sha' => 'update' }],
                  'files' => [{ 'filename' => '.changeset/dependabot-pr-326.md', 'status' => 'added' }] }
    assert_nil DependabotReviewer.dependency_commit_rejection([update, changeset], 'base', 'head', 326, 2)
    assert DependabotReviewer.dependency_commit_rejection([update, changeset], 'base', 'head', 325, 2)
    assert DependabotReviewer.dependency_commit_rejection([update, changeset], 'old', 'head', 326, 2)
    assert DependabotReviewer.dependency_commit_rejection([update, changeset], 'base', 'head', 326, 3)
  end

  def test_requires_both_generated_files_only_for_an_opted_in_mixed_workspace_update
    files = %w[pnpm-lock.yaml terminal/package.json web/package.json].map do |name|
      { 'filename' => name, 'status' => 'modified' }
    end
    update = { 'sha' => 'update', 'author' => { 'login' => 'dependabot[bot]' }, 'committer' => { 'login' => 'web-flow' },
               'parents' => [{ 'sha' => 'base' }], 'commit' => { 'verification' => { 'verified' => true } }, 'files' => files }
    patch = { 'filename' => '.changeset/dependabot-pr-30.md', 'status' => 'added' }
    no_bump = { 'filename' => '.changeset/dependabot-pr-30-no-bump.md', 'status' => 'added' }
    changeset = { 'sha' => 'head', 'author' => { 'login' => 'github-actions[bot]' }, 'parents' => [{ 'sha' => 'update' }],
                  'files' => [no_bump, patch] }
    options = { extra_manifests: %w[terminal/package.json web/package.json], no_bump_manifests: ['web/package.json'] }
    reviewer = DependabotReviewer
    assert_nil reviewer.dependency_commit_rejection([update, changeset], 'base', 'head', 30, 5, **options)
    assert reviewer.dependency_commit_rejection([update, changeset], 'base', 'head', 30, 5, extra_manifests: options[:extra_manifests])
    assert reviewer.dependency_commit_rejection([update, changeset.merge('files' => [patch])], 'base', 'head', 30, 4, **options)
    assert reviewer.dependency_commit_rejection([update, changeset.merge('files' => [patch, no_bump.merge('status' => 'modified')])],
                                              'base', 'head', 30, 5, **options)

    private_only = update.merge('files' => files.reject { |file| file['filename'] == 'terminal/package.json' })
    assert_nil reviewer.dependency_commit_rejection([private_only, changeset.merge('files' => [patch])],
                                                   'base', 'head', 30, 3, **options)
    assert reviewer.dependency_commit_rejection([private_only, changeset], 'base', 'head', 30, 4, **options)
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

  def test_labels_a_green_current_pr_with_a_zero_major_minor_update_without_approving_it
    writes = review_writes(to: '0.6.0')
    assert_equal ['labels', 'issues/30/comments', 'issues/30/labels'], writes.map(&:first)
    assert_includes writes.first.last, 'name=Human Review Needed'
    assert_match(/0\.5\.7.*0\.6\.0.*only patch updates/, writes[1].last.last)
    assert_equal ['-X', 'POST', '-f', 'labels[]=Human Review Needed'], writes.last.last
    assert_empty review_writes(to: '0.6.0', labeled: true)
  end

  def test_labels_an_unsupported_ecosystem_without_approving_it
    writes = review_writes(ref: 'dependabot/github_actions/update', label_exists: true)
    assert_equal ['issues/30/comments', 'issues/30/labels'], writes.map(&:first)
    assert_match(/GitHub Actions updates are not enabled/, writes.first.last.last)
  end

  def test_explains_the_extra_commit_on_a_green_minor_update
    writes = review_writes(from: '1.81.0', to: '1.82.0', commit_count: 3, label_exists: true)
    assert_equal ['issues/30/comments', 'issues/30/labels'], writes.map(&:first)
    assert_match(/3 commits.*at most one generated Changeset commit/, writes.first.last.last)
  end

  def test_explains_unrelated_files_in_the_changeset_commit
    writes = review_writes(to: '0.5.8', commit_count: 2, label_exists: true)
    assert_equal ['issues/30/comments', 'issues/30/labels'], writes.map(&:first)
    assert_match(/second commit must only add the expected Changeset/, writes.first.last.last)
  end

  def test_leaves_labels_alone_while_checks_or_branch_freshness_are_unresolved
    assert_empty review_writes(conclusion: nil)
    assert_empty review_writes(conclusion: 'failure')
    assert_empty review_writes(conclusion: 'failure', labeled: true)
    assert_empty review_writes(behind: 1)
    assert_empty review_writes(latest_head: 'updated')
    assert_empty review_writes(latest_base: 'updated')
    assert_raises(IOError) { review_writes(behind: IOError.new('GitHub comparison unavailable')) }
  end

  def test_clears_only_the_managed_label_after_approving_the_eligible_head
    writes = review_writes(to: '0.5.8', labeled: true)
    assert_equal ['pulls/30/reviews', 'issues/30/labels/Human%20Review%20Needed'], writes.map(&:first)
    assert_includes writes.first.last, 'commit_id=head'
    assert_equal ['-X', 'DELETE'], writes.last.last

    writes = review_writes(to: '0.5.8', labeled: true, already_approved: true)
    assert_equal [['issues/30/labels/Human%20Review%20Needed', ['-X', 'DELETE']]], writes
  end

  private

  def review_writes(from: '0.5.7', to: '0.6.0', labeled: false, label_exists: false, conclusion: 'success', behind: 0,
                    latest_head: 'head', latest_base: 'base', already_approved: false, commit_count: 1,
                    ref: 'dependabot/npm_and_yarn/update')
    reviewer = DependabotReviewer
    repo = 'grasdouble/Kitia'
    policy = reviewer::REPOSITORIES.fetch(repo)
    labels = [{ 'name' => 'dependencies' }]
    labels << { 'name' => 'Human Review Needed' } if labeled
    pr = {
      'number' => 30, 'state' => 'open', 'draft' => false, 'commits' => commit_count, 'changed_files' => commit_count == 2 ? 3 : 1,
      'user' => { 'login' => 'dependabot[bot]' }, 'labels' => labels, 'base' => { 'ref' => 'main' },
      'head' => { 'ref' => ref, 'sha' => 'head', 'repo' => { 'full_name' => repo } }
    }
    commit = {
      'sha' => commit_count == 2 ? 'update' : 'head', 'author' => { 'login' => 'dependabot[bot]' },
      'committer' => { 'login' => 'web-flow' },
      'parents' => [{ 'sha' => behind == 1 ? 'old' : 'base' }],
      'commit' => {
        'verification' => { 'verified' => true },
        'message' => "Update dependencies\n\n---\nupdated-dependencies:\n- dependency-name: tool\n  dependency-type: direct:development\n...\n"
      },
      'files' => [{ 'filename' => 'pnpm-lock.yaml', 'status' => 'modified' }]
    }
    state = {
      'headRefOid' => 'head', 'reviewDecision' => already_approved ? 'APPROVED' : 'REVIEW_REQUIRED',
      'mergeStateStatus' => already_approved ? 'CLEAN' : 'BLOCKED',
      'latestOpinionatedReviews' => { 'nodes' => [], 'pageInfo' => { 'hasNextPage' => false } }
    }
    writes = []
    pulls = bases = 0
    api = lambda do |_repo, path, *args|
      case path
      when 'pulls/30'
        pulls += 1
        pulls == 1 ? pr : pr.merge('head' => pr.fetch('head').merge('sha' => latest_head))
      when 'git/ref/heads/main'
        bases += 1
        { 'object' => { 'sha' => bases == 1 ? 'base' : latest_base } }
      when 'commits/head/check-runs?filter=latest&per_page=100'
        { 'check_runs' => policy.fetch('required_checks').map { |name| check(name).merge('conclusion' => conclusion) } }
      when 'pulls/30/commits' then (commit_count == 2 ? %w[update head] : ['head']).map { |sha| { 'sha' => sha } }
      when 'commits/update' then commit
      when 'commits/head'
        commit_count == 2 ? { 'sha' => 'head', 'author' => { 'login' => 'github-actions[bot]' }, 'parents' => [{ 'sha' => 'update' }],
                              'files' => [{ 'filename' => '.changeset/dependabot-pr-30.md', 'status' => 'added' },
                                          { 'filename' => 'AGENTS.md', 'status' => 'modified' }] } : commit
      when 'compare/base...head?per_page=1'
        raise behind if behind.is_a?(Exception)

        { 'behind_by' => behind }
      when 'labels?per_page=100' then [label_exists ? [{ 'name' => 'Human Review Needed' }] : []]
      when 'labels', 'issues/30/comments', 'issues/30/labels', 'issues/30/labels/Human%20Review%20Needed'
        writes << [path, args]
      when 'pulls/30/reviews'
        writes << [path, args]
        { 'state' => 'APPROVED', 'commit_id' => 'head', 'user' => { 'id' => reviewer::BOT_ID } }
      else raise "Unexpected GitHub request: #{path}"
      end
    end
    raw_lock = ->(_repo, sha) { lock('tool' => (sha == 'base' ? from : to)) }
    reviewer.stub(:api, api) do
      reviewer.stub(:review_state, state) do
        reviewer.stub(:raw_lock, raw_lock) do
          capture_io { reviewer.approve(repo, 30, policy) }
        end
      end
    end
    writes
  end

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
                    author: 'dependabot[bot]', committer: 'web-flow', parent: 'base', verified: true, followup: false)
    commit = {
      'sha' => 'head', 'author' => { 'login' => author }, 'committer' => { 'login' => committer },
      'parents' => [{ 'sha' => parent }],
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
    DependabotActions.rejection_reason(commits, 'base', followup ? 'automation' : 'head', 1, allowlist: allowlist,
                                       load_workflow: load_workflow, tag_sha: ->(repo, tag) { tags.fetch([repo, tag], nil) }).nil?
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

  def packages_lock(resolutions)
    "packages:\n" + resolutions.map { |key, value| "\n  #{key}:\n    resolution: #{value}\n" }.join
  end

  def lock(dependencies)
    YAML.dump('importers' => { '.' => { 'packageManagerDependencies' => {} } }) +
      YAML.dump('importers' => { 'packages/app' => { 'devDependencies' => dependencies.transform_values { |version| { 'version' => version } } } })
  end
end
