require 'json'
require 'open3'
require 'uri'
require 'yaml'
require_relative 'dependabot_actions'

module DependabotReviewer
  SLUG = 'grasdouble-dependabot-reviewer'.freeze
  BOT = "#{SLUG}[bot]".freeze
  BOT_ID = 362_407_270
  BOT_NODE_ID = 'BOT_kgDOFZnlZg'.freeze
  DEPENDABOT = 'dependabot[bot]'.freeze
  ACTIONS_BOT = 'github-actions[bot]'.freeze
  ACTIONS_APP_ID = 15_368
  HUMAN_REVIEW_LABEL = 'Human Review Needed'.freeze
  REPOSITORIES = JSON.parse(File.read(File.join(__dir__, 'dependabot-repositories.json'))).freeze
  SECTIONS = %w[dependencies devDependencies optionalDependencies].freeze
  DIRECT_TYPES = %w[direct:production direct:development].freeze
  VERSION = /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/
  MANIFEST = %r{\A(?:packages/(?:[^/]+/)+)?package\.json\z}

  def self.protected?(rules, required_checks, fresh_reviews: false)
    return false if required_checks.empty?

    reviews = rules.select { |rule| rule['type'] == 'pull_request' }.map { |rule| rule.fetch('parameters') }
    return false unless reviews.any? { |rule| rule['required_approving_review_count'].to_i.positive? }
    return false if reviews.any? { |rule| rule['require_code_owner_review'] }
    if fresh_reviews
      return false unless reviews.any? do |rule|
        rule['required_approving_review_count'].to_i.positive? &&
          rule['require_last_push_approval'] && rule['dismiss_stale_reviews_on_push'] && rule['required_review_thread_resolution']
      end
    end

    contexts = rules.select { |rule| rule['type'] == 'required_status_checks' }
                    .map { |rule| rule.fetch('parameters') }
    expected = required_checks.map { |name| [name, ACTIONS_APP_ID] }
    all_checks = contexts.flat_map { |rule| rule.fetch('required_status_checks') }.map { |check| check.values_at('context', 'integration_id') }
    strict_checks = contexts.select { |rule| rule['strict_required_status_checks_policy'] == true }
                            .flat_map { |rule| rule.fetch('required_status_checks') }.map { |check| check.values_at('context', 'integration_id') }
    (all_checks - expected).empty? && (expected - strict_checks).empty?
  end

  def self.checks_passed?(checks, sha, required_checks)
    required_checks.all? do |name|
      check = checks.find { |entry| entry['name'] == name && entry.dig('app', 'id') == ACTIONS_APP_ID }
      check && check.values_at('head_sha', 'status', 'conclusion') == [sha, 'completed', 'success']
    end
  end

  def self.needs_approval?(pr, sha)
    return false unless pr.values_at('headRefOid', 'reviewDecision', 'mergeStateStatus') == [sha, 'REVIEW_REQUIRED', 'BLOCKED']

    reviews = pr.fetch('latestOpinionatedReviews')
    return false if reviews.dig('pageInfo', 'hasNextPage')

    reviews.fetch('nodes').none? do |review|
      review['state'] == 'APPROVED' && review.dig('author', 'id') == BOT_NODE_ID && review.dig('commit', 'oid') == sha
    end
  end

  def self.dependency_commit(commits, base, head, number, changed_files, extra_manifests: [], no_bump_manifests: [])
    return unless (1..2).cover?(commits.length) && commits.last['sha'] == head

    update, changeset = commits
    return unless update.dig('author', 'login') == DEPENDABOT && update.dig('commit', 'verification', 'verified') == true
    return unless update.fetch('parents').map { |parent| parent['sha'] } == [base]

    files = update.fetch('files')
    return unless files.any? { |file| file['filename'] == 'pnpm-lock.yaml' } && files.all? do |file|
      name = file.fetch('filename')
      file['status'] == 'modified' && (name == 'pnpm-lock.yaml' || MANIFEST.match?(name) || extra_manifests.include?(name))
    end

    changeset_count = 0
    if changeset
      return unless changeset.dig('author', 'login') == ACTIONS_BOT && changeset.fetch('parents').map { |parent| parent['sha'] } == [update['sha']]
      paths = [".changeset/dependabot-pr-#{number}.md"]
      if !no_bump_manifests.empty?
        manifests = files.map { |file| file.fetch('filename') }.grep(%r{/package\.json\z})
        if (manifests & no_bump_manifests).any? && (manifests - no_bump_manifests).any?
          paths << ".changeset/dependabot-pr-#{number}-no-bump.md"
        end
      end
      entries = changeset.fetch('files').map { |file| file.values_at('filename', 'status') }
      return unless entries.sort == paths.map { |path| [path, 'added'] }.sort

      changeset_count = paths.length
    end
    return unless changed_files == files.length + changeset_count

    update
  end

  def self.metadata(commit)
    fragment = commit.dig('commit', 'message').match(/^---\n(.*?)^\.\.\.$/m)
    fragment && YAML.safe_load(fragment[1]).fetch('updated-dependencies', nil)
  end

  def self.direct_versions(lock)
    # pnpm can emit multiple documents. Parse only the top-level importer blocks,
    # not unrelated package records containing pnpm-specific registry URLs.
    lock.scan(/^importers:[ \t]*\r?\n(?:[ \t][^\r\n]*(?:\r?\n|\z)|\r?\n)*/).each_with_object({}) do |block, versions|
      YAML.safe_load(block).fetch('importers').each do |path, importer|
        SECTIONS.each do |section|
          importer.fetch(section, {}).each do |name, dependency|
            versions[[path, section, name]] = dependency.fetch('version').split('(', 2).first
          end
        end
      end
    end
  end

  def self.eligible_versions?(updates, parent_lock, head_lock)
    return false unless updates.is_a?(Array) && !updates.empty? && updates.all? do |update|
      update['dependency-name'].is_a?(String) && DIRECT_TYPES.include?(update['dependency-type'])
    end

    before = direct_versions(parent_lock)
    after = direct_versions(head_lock)
    changed = (before.keys | after.keys).select { |key| before[key] != after[key] }
    return false unless changed.map(&:last).uniq.sort == updates.map { |update| update.fetch('dependency-name') }.uniq.sort

    changed.all? do |key|
      from, to = before[key], after[key]
      next false unless VERSION.match?(from) && VERSION.match?(to)

      old_version = from.split('.').map(&:to_i)
      new_version = to.split('.').map(&:to_i)
      next false if old_version.first.zero? && old_version[1] != new_version[1]

      old_version.first == new_version.first && (old_version <=> new_version).negative?
    end
  end

  def self.review_state(repository, number)
    owner, name = repository.split('/')
    query = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $number) {
            headRefOid
            reviewDecision
            mergeStateStatus
            latestOpinionatedReviews(first: 100) {
              pageInfo { hasNextPage }
              nodes { state authorCanPushToRepository author { __typename ... on Bot { id } } commit { oid } }
            }
          }
        }
      }
    GRAPHQL
    result = gh('api', 'graphql', '-H', 'X-Github-Next-Global-ID: 1',
                '-f', "query=#{query}", '-f', "owner=#{owner}", '-f', "name=#{name}", '-F', "number=#{number}")
    JSON.parse(result).fetch('data').fetch('repository').fetch('pullRequest')
  end

  def self.dependabot_pr?(pr, repository)
    policy = REPOSITORIES[repository]
    return false unless policy

    pr.values_at('state', 'draft') == ['open', false] && pr.dig('user', 'login') == DEPENDABOT &&
      pr.dig('base', 'ref') == policy.fetch('branch') && pr.dig('head', 'repo', 'full_name') == repository &&
      pr.dig('head', 'ref').start_with?('dependabot/')
  end

  def self.target?(pr, repository)
    return false unless dependabot_pr?(pr, repository)

    ref = pr.dig('head', 'ref')
    ref.start_with?('dependabot/npm_and_yarn/') ||
      (REPOSITORIES.fetch(repository).key?('actions') && ref.start_with?(DependabotActions::BRANCH_PREFIX))
  end

  def self.run(repository, slug)
    abort 'Unexpected reviewer GitHub App.' unless slug == SLUG

    policy = REPOSITORIES.fetch(repository)
    return unless rules_match?(repository, policy)

    open_pulls(repository, policy.fetch('branch')).each do |pr|
      approve(repository, pr.fetch('number'), policy) if dependabot_pr?(pr, repository)
    end
  end

  def self.rules_match?(repository, policy)
    branch = URI.encode_www_form_component(policy.fetch('branch'))
    rules = api(repository, "rules/branches/#{branch}?per_page=100")
    return true if protected?(rules, policy.fetch('required_checks'), fresh_reviews: policy['fresh_reviews'])

    puts "::warning::#{repository} does not require the configured approval and strict CI checks."
    false
  end

  def self.open_pulls(repository, branch)
    base = URI.encode_www_form_component(branch)
    api(repository, "pulls?state=open&base=#{base}&per_page=100", '--paginate', '--slurp').flatten(1)
  end

  def self.branch_head(repository, branch)
    api(repository, "git/ref/heads/#{branch}").fetch('object').fetch('sha')
  end

  def self.required_checks_passed?(repository, sha, required_checks)
    checks = api(repository, "commits/#{sha}/check-runs?filter=latest&per_page=100").fetch('check_runs')
    checks_passed?(checks, sha, required_checks)
  end

  def self.eligible?(repository, pr, base, sha, policy)
    number = pr.fetch('number')
    commits = api(repository, "pulls/#{number}/commits").map { |commit| api(repository, "commits/#{commit.fetch('sha')}") }
    changed_files = pr.fetch('changed_files')
    if pr.dig('head', 'ref').start_with?(DependabotActions::BRANCH_PREFIX)
      DependabotActions.eligible?(commits, base, sha, changed_files, allowlist: policy.fetch('actions'),
                                  load_workflow: ->(file, ref) { raw_file(repository, file, ref) })
    else
      update = dependency_commit(commits, base, sha, number, changed_files,
                                 extra_manifests: policy.fetch('extra_manifests', []),
                                 no_bump_manifests: policy.fetch('no_bump_manifests', []))
      update && eligible_versions?(metadata(update), raw_lock(repository, base), raw_lock(repository, sha))
    end
  end

  def self.approve(repository, number, policy)
    path = "pulls/#{number}"
    pr = api(repository, path)
    return unless dependabot_pr?(pr, repository)

    sha = pr.dig('head', 'sha')
    state = review_state(repository, number)
    unless needs_approval?(state, sha) || (human_review_label?(pr) && approved_head?(state, sha))
      return puts "#{repository}##{number} is not ready for automatic approval."
    end

    unless required_checks_passed?(repository, sha, policy.fetch('required_checks'))
      return puts "#{repository}##{number} is waiting for required checks on #{sha}."
    end

    branch = policy.fetch('branch')
    base = branch_head(repository, branch)
    eligible = target?(pr, repository) && (1..2).cover?(pr['commits']) && eligible?(repository, pr, base, sha, policy)
    if !eligible && api(repository, "compare/#{base}...#{sha}?per_page=1").fetch('behind_by') != 0
      return puts "#{repository}##{number} is not up to date with #{branch}."
    end

    current = api(repository, path)
    return unless dependabot_pr?(current, repository) && current.dig('head', 'sha') == sha
    return unless branch_head(repository, branch) == base
    state = review_state(repository, number)
    if needs_approval?(state, sha)
      unless eligible
        puts "#{repository}##{number} is outside the update policy and needs human review."
        add_human_review_label(repository, number) unless human_review_label?(current)
        return
      end

      review = api(repository, "#{path}/reviews", '-X', 'POST', '-f', 'event=APPROVE', '-f', "commit_id=#{sha}",
                   '-f', 'body=Automated approval: required CI checks passed for this eligible Dependabot revision.')
      unless review.values_at('state', 'commit_id') == ['APPROVED', sha] && review.dig('user', 'id') == BOT_ID
        abort 'GitHub did not record the expected app approval.'
      end

      puts "#{BOT} approved commit #{sha} for #{repository}##{number}."
    elsif !eligible || !approved_head?(state, sha)
      return
    end

    if human_review_label?(current)
      label = URI::DEFAULT_PARSER.escape(HUMAN_REVIEW_LABEL)
      api(repository, "issues/#{number}/labels/#{label}", '-X', 'DELETE')
    end
  end

  def self.approved_head?(state, sha)
    state.values_at('headRefOid', 'reviewDecision', 'mergeStateStatus') == [sha, 'APPROVED', 'CLEAN']
  end

  def self.human_review_label?(pr)
    pr.fetch('labels').any? { |label| label.fetch('name').casecmp?(HUMAN_REVIEW_LABEL) }
  end

  def self.add_human_review_label(repository, number)
    labels = api(repository, 'labels?per_page=100', '--paginate', '--slurp').flatten(1)
    unless labels.any? { |label| label.fetch('name').casecmp?(HUMAN_REVIEW_LABEL) }
      api(repository, 'labels', '-X', 'POST', '-f', "name=#{HUMAN_REVIEW_LABEL}", '-f', 'color=fbca04',
          '-f', 'description=Dependabot update outside the automatic approval policy')
    end
    api(repository, "issues/#{number}/labels", '-X', 'POST', '-f', "labels[]=#{HUMAN_REVIEW_LABEL}")
  end

  def self.raw_lock(repository, sha)
    raw_file(repository, 'pnpm-lock.yaml', sha)
  end

  def self.raw_file(repository, file, sha)
    gh('api', "repos/#{repository}/contents/#{file}?ref=#{sha}", '-H', 'Accept: application/vnd.github.raw+json')
  end

  def self.api(repository, path, *options)
    JSON.parse(gh('api', "repos/#{repository}/#{path}", *options))
  end

  def self.gh(*args)
    output, error, status = Open3.capture3('gh', *args)
    abort error unless status.success?

    output
  end
end

if $PROGRAM_NAME == __FILE__
  DependabotReviewer.run(ENV.fetch('REVIEWER_REPOSITORY'), ENV.fetch('REVIEWER_APP_SLUG'))
end
