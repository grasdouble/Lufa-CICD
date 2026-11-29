require 'json'
require 'open3'
require 'yaml'

module DependabotReviewer
  SLUG = 'grasdouble-dependabot-reviewer'.freeze
  BOT = "#{SLUG}[bot]".freeze
  BOT_ID = 362_407_270
  BOT_NODE_ID = 'BOT_kgDOFZnlZg'.freeze
  DEPENDABOT = 'dependabot[bot]'.freeze
  ACTIONS_BOT = 'github-actions[bot]'.freeze
  ACTIONS_APP_ID = 15_368
  REQUIRED_CHECKS = %w[Check-lint validate-changesets].freeze
  SECTIONS = %w[dependencies devDependencies optionalDependencies].freeze
  DIRECT_TYPES = %w[direct:production direct:development].freeze
  VERSION = /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/
  MANIFEST = %r{\A(?:packages/(?:[^/]+/)+)?package\.json\z}

  def self.protected?(rules)
    return false unless rules.any? do |rule|
      rule['type'] == 'pull_request' && rule.dig('parameters', 'required_approving_review_count').to_i.positive?
    end

    contexts = rules.select { |rule| rule['type'] == 'required_status_checks' }
                    .map { |rule| rule.fetch('parameters') }
    expected = REQUIRED_CHECKS.map { |name| [name, ACTIONS_APP_ID] }
    all_checks = contexts.flat_map { |rule| rule.fetch('required_status_checks') }.map { |check| check.values_at('context', 'integration_id') }
    strict_checks = contexts.select { |rule| rule['strict_required_status_checks_policy'] == true }
                            .flat_map { |rule| rule.fetch('required_status_checks') }.map { |check| check.values_at('context', 'integration_id') }
    (all_checks - expected).empty? && (expected - strict_checks).empty?
  end

  def self.checks_passed?(checks, sha)
    REQUIRED_CHECKS.all? do |name|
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

  def self.dependency_commit(commits, base, head, number, changed_files)
    return unless (1..2).cover?(commits.length) && commits.last['sha'] == head

    update, changeset = commits
    return unless update.dig('author', 'login') == DEPENDABOT && update.dig('commit', 'verification', 'verified') == true
    return unless update.fetch('parents').map { |parent| parent['sha'] } == [base]

    files = update.fetch('files')
    return unless files.any? { |file| file['filename'] == 'pnpm-lock.yaml' } && files.all? do |file|
      name = file.fetch('filename')
      file['status'] == 'modified' && (name == 'pnpm-lock.yaml' || MANIFEST.match?(name))
    end

    if changeset
      return unless changeset.dig('author', 'login') == ACTIONS_BOT && changeset.fetch('parents').map { |parent| parent['sha'] } == [update['sha']]
      return unless changeset.fetch('files').map { |file| file.values_at('filename', 'status') } ==
                    [[".changeset/dependabot-pr-#{number}.md", 'added']]
    end
    return unless changed_files == files.length + (changeset ? 1 : 0)

    update
  end

  def self.metadata(commit)
    fragment = commit.dig('commit', 'message').match(/^---\n(.*?)^\.\.\.$/m)
    fragment && YAML.safe_load(fragment[1]).fetch('updated-dependencies', nil)
  end

  def self.direct_versions(lock)
    # pnpm 12 puts package-manager and workspace data in separate YAML documents.
    lock.split(/^---[ \t]*\r?$/).reject { |document| document.strip.empty? }.each_with_object({}) do |document, versions|
      YAML.safe_load(document).fetch('importers').each do |path, importer|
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
              nodes { state author { ... on Bot { id } } commit { oid } }
            }
          }
        }
      }
    GRAPHQL
    result = gh('api', 'graphql', '-H', 'X-Github-Next-Global-ID: 1',
                '-f', "query=#{query}", '-f', "owner=#{owner}", '-f', "name=#{name}", '-F', "number=#{number}")
    JSON.parse(result).fetch('data').fetch('repository').fetch('pullRequest')
  end

  def self.target?(pr, repository)
    pr.values_at('state', 'draft') == ['open', false] && pr.dig('user', 'login') == DEPENDABOT &&
      pr.dig('base', 'ref') == 'main' && pr.dig('head', 'repo', 'full_name') == repository &&
      pr.dig('head', 'ref').start_with?('dependabot/npm_and_yarn/')
  end

  def self.run(repository, slug)
    abort 'Unexpected reviewer GitHub App.' unless slug == SLUG

    rules = api(repository, 'rules/branches/main?per_page=100')
    abort 'Target does not require the expected approval and strict CI checks.' unless protected?(rules)

    pages = api(repository, 'pulls?state=open&base=main&per_page=100', '--paginate', '--slurp')
    pages.flatten(1).each do |pr|
      approve(repository, pr.fetch('number')) if target?(pr, repository)
    end
  end

  def self.approve(repository, number)
    path = "pulls/#{number}"
    pr = api(repository, path)
    return unless target?(pr, repository) && (1..2).cover?(pr['commits'])

    sha = pr.dig('head', 'sha')
    return puts 'The current commit does not need an automatic approval.' unless needs_approval?(review_state(repository, number), sha)

    checks = api(repository, "commits/#{sha}/check-runs?filter=latest&per_page=100").fetch('check_runs')
    return puts 'Required checks have not passed for the current commit.' unless checks_passed?(checks, sha)

    base = api(repository, 'git/ref/heads/main').dig('object', 'sha')
    commits = api(repository, "#{path}/commits").map { |commit| api(repository, "commits/#{commit.fetch('sha')}") }
    update = dependency_commit(commits, base, sha, number, pr.fetch('changed_files'))
    unless update && eligible_versions?(metadata(update), raw_lock(repository, base), raw_lock(repository, sha))
      return puts 'The update is outside the reviewer policy or no longer up to date.'
    end

    current = api(repository, path)
    return unless target?(current, repository) && current.dig('head', 'sha') == sha
    return unless api(repository, 'git/ref/heads/main').dig('object', 'sha') == base
    return unless needs_approval?(review_state(repository, number), sha)

    review = api(repository, "#{path}/reviews", '-X', 'POST', '-f', 'event=APPROVE', '-f', "commit_id=#{sha}",
                 '-f', 'body=Automated approval: required CI checks passed for this eligible Dependabot revision.')
    unless review.values_at('state', 'commit_id') == ['APPROVED', sha] && review.dig('user', 'id') == BOT_ID
      abort 'GitHub did not record the expected app approval.'
    end

    puts "#{BOT} approved commit #{sha} for #{repository}##{number}."
  end

  def self.raw_lock(repository, sha)
    gh('api', "repos/#{repository}/contents/pnpm-lock.yaml?ref=#{sha}", '-H', 'Accept: application/vnd.github.raw+json')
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
