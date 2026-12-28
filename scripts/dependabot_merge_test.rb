require 'minitest/autorun'
require 'minitest/mock'
require_relative 'dependabot_merge'

class DependabotMergeTest < Minitest::Test
  Policy = DependabotReviewer
  KITIA = 'grasdouble/Kitia'.freeze
  CORE = 'grasdouble/Lufa-Core'.freeze
  APP = { '__typename' => 'Bot', 'id' => Policy::BOT_NODE_ID }.freeze
  HUMAN = { '__typename' => 'User' }.freeze

  def test_merges_the_exact_app_reviewed_kitia_npm_update
    result, requests = run_candidate
    assert_equal 'squash', result
    assert_equal [['-X', 'PUT', '-f', 'sha=head', '-f', 'merge_method=squash']], requests
  end

  def test_rejects_wrong_reviews_skipped_checks_drift_and_stale_heads
    [
      { reviewer: HUMAN }, { review_sha: 'earlier-head' }, { counted: false },
      { skipped_check: true }, { ref: 'refs/heads/feature' }, { strict: false },
      { fresh_reviews: false }, { latest_base: 'moved-base' }, { latest_head: 'moved-head' },
      { manifest: 'docs/readme.md' }, { to_version: '5.0.0' }, { committer: 'contributor' },
      { head_scripts: { 'postinstall' => 'curl evil' } }, { head_integrity: 'sha512-changed' }
    ].each do |options|
      result, requests = run_candidate(**options)
      assert_nil result, options.inspect
      assert_empty requests, options.inspect
    end
  end

  def test_preserves_core_human_approval_only_for_an_eligible_npm_update
    options = { repository: CORE, reviewer: HUMAN, review_sha: 'earlier-head', manifest: 'packages/example/package.json' }
    assert_equal 'squash', run_candidate(**options).first
    assert_nil run_candidate(**options.merge(to_version: '5.0.0')).first
  end

  private

  def run_candidate(repository: KITIA, reviewer: APP, review_sha: 'head', counted: true,
                    skipped_check: false, ref: 'refs/heads/main', strict: true, fresh_reviews: true,
                    latest_base: 'base', latest_head: 'head', manifest: 'terminal/package.json', to_version: '4.1.1',
                    committer: 'web-flow', head_scripts: {}, head_integrity: 'sha512-kept')
    policy = Policy::REPOSITORIES.fetch(repository)
    required_checks = policy.fetch('required_checks')
    requests = []
    pr = {
      'number' => 10, 'state' => 'open', 'draft' => false, 'user' => { 'login' => 'dependabot[bot]' },
      'base' => { 'ref' => 'main' }, 'commits' => 1, 'changed_files' => 2,
      'head' => { 'ref' => 'dependabot/npm_and_yarn/updates', 'sha' => 'head', 'repo' => { 'full_name' => repository } }
    }
    commit = {
      'sha' => 'head', 'parents' => [{ 'sha' => 'base' }], 'author' => { 'login' => 'dependabot[bot]' },
      'committer' => { 'login' => committer },
      'commit' => {
        'verification' => { 'verified' => true },
        'message' => "Update dependencies\n\n---\nupdated-dependencies:\n- dependency-name: tool\n  dependency-type: direct:development\n...\n"
      },
      'files' => [manifest, 'pnpm-lock.yaml'].map { |file| { 'filename' => file, 'status' => 'modified' } }
    }
    rules = [
      { 'type' => 'pull_request', 'parameters' => {
        'required_approving_review_count' => 1, 'require_last_push_approval' => fresh_reviews,
        'dismiss_stale_reviews_on_push' => fresh_reviews, 'required_review_thread_resolution' => fresh_reviews
      } },
      { 'type' => 'required_status_checks', 'parameters' => {
        'strict_required_status_checks_policy' => strict,
        'required_status_checks' => required_checks.map { |name| { 'context' => name, 'integration_id' => 15_368 } }
      } }
    ]
    state = {
      'headRefOid' => 'head', 'reviewDecision' => 'APPROVED', 'mergeStateStatus' => 'CLEAN',
      'latestOpinionatedReviews' => { 'nodes' => [{
        'state' => 'APPROVED', 'authorCanPushToRepository' => counted, 'author' => reviewer,
        'commit' => { 'oid' => review_sha }
      }] }
    }
    base_requests = 0
    pull_requests = 0
    api = lambda do |_repo, path, *args|
      case path
      when 'rules/branches/main?per_page=100' then rules
      when 'pulls?state=open&base=main&per_page=100' then [[pr]]
      when 'pulls/10'
        pull_requests += 1
        pull_requests == 1 ? pr : pr.merge('head' => pr.fetch('head').merge('sha' => latest_head))
      when 'pulls/10/commits', 'commits/head' then path.start_with?('pulls/') ? [commit] : commit
      when 'git/ref/heads/main'
        base_requests += 1
        { 'object' => { 'sha' => base_requests == 1 ? 'base' : latest_base } }
      when 'commits/head/check-runs?filter=latest&per_page=100'
        { 'check_runs' => required_checks.map do |name|
          { 'name' => name, 'head_sha' => 'head', 'status' => 'completed', 'app' => { 'id' => 15_368 },
            'conclusion' => skipped_check && name == required_checks.last ? 'skipped' : 'success' }
        end }
      when 'pulls/10/merge'
        requests << args
        { 'merged' => true, 'sha' => 'squash' }
      else
        raise "Unexpected GitHub request: #{path}"
      end
    end
    lock = lambda do |_repo, sha|
      "importers:\n  .:\n    devDependencies:\n      tool:\n        version: #{sha == 'base' ? '4.1.0' : to_version}\n" \
        "packages:\n  kept@1.0.0:\n    resolution: {integrity: #{sha == 'base' ? 'sha512-kept' : head_integrity}}\n"
    end
    package_json = lambda do |_repo, _file, sha|
      JSON.generate('scripts' => sha == 'base' ? {} : head_scripts,
                    'devDependencies' => { 'tool' => sha == 'base' ? '4.1.0' : to_version })
    end
    result = nil
    Policy.stub(:api, api) do
      Policy.stub(:review_state, state) do
        Policy.stub(:raw_lock, lock) do
          Policy.stub(:raw_file, package_json) do
            capture_io { result = DependabotMerge.run(repository, ref) }
          end
        end
      end
    end
    [result, requests]
  end
end
