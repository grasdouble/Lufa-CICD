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
  RANGE_SECTIONS = (SECTIONS + %w[peerDependencies]).freeze
  # Plain semver ranges only: no URL, path, git or `npm:` alias specifiers.
  COMPARATOR = /(?:[~^]|[<>]=?|=)? *v?\d+(?:\.(?:\d+|x|\*)){0,2}/.freeze
  RANGE = /\A#{COMPARATOR}(?:(?: *\|\| *| +)#{COMPARATOR})*\z/.freeze
  REGISTRY_KEY = %r{\A((?:@[\w.~-]+/)?[\w.~-]+)@(\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.+-]+)?)\z}.freeze
  INTEGRITY = %r{\Asha(?:1|512)-[A-Za-z0-9+/]+=*\z}.freeze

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

  def self.dependency_commit_rejection(commits, base, head, number, changed_files, extra_manifests: [], no_bump_manifests: [])
    unless (1..2).cover?(commits.length) && commits.last['sha'] == head
      return 'The commit list does not match the reviewed revision or contains unexpected commits.'
    end

    update, changeset = commits
    unless DependabotActions.signed_by_dependabot?(update)
      return 'The first commit must be a verified, signed Dependabot commit.'
    end
    return 'The Dependabot commit must be based directly on the current target branch.' unless update.fetch('parents').map { |parent| parent['sha'] } == [base]

    files = update.fetch('files')
    allowed_files = files.any? { |file| file['filename'] == 'pnpm-lock.yaml' } && files.all? do |file|
      name = file.fetch('filename')
      file['status'] == 'modified' && (name == 'pnpm-lock.yaml' || MANIFEST.match?(name) || extra_manifests.include?(name))
    end
    return 'The Dependabot commit must update `pnpm-lock.yaml` and may only also modify supported `package.json` files.' unless allowed_files

    changeset_count = 0
    if changeset
      unless changeset.dig('author', 'login') == ACTIONS_BOT && changeset.fetch('parents').map { |parent| parent['sha'] } == [update['sha']]
        return 'The second commit must be the generated Changeset commit from GitHub Actions, directly after the Dependabot commit.'
      end
      paths = [".changeset/dependabot-pr-#{number}.md"]
      if !no_bump_manifests.empty?
        manifests = files.map { |file| file.fetch('filename') }.grep(%r{/package\.json\z})
        if (manifests & no_bump_manifests).any? && (manifests - no_bump_manifests).any?
          paths << ".changeset/dependabot-pr-#{number}-no-bump.md"
        end
      end
      entries = changeset.fetch('files').map { |file| file.values_at('filename', 'status') }
      return 'The second commit must only add the expected Changeset files.' unless entries.sort == paths.map { |path| [path, 'added'] }.sort

      changeset_count = paths.length
    end
    return 'The PR diff contains changes not accounted for by the dependency and Changeset commits.' unless changed_files == files.length + changeset_count

    nil
  end

  def self.metadata(commit)
    fragment = commit.dig('commit', 'message').match(/^---\n(.*?)^\.\.\.$/m)
    fragment && YAML.safe_load(fragment[1]).fetch('updated-dependencies', nil)
  end

  def self.lock_documents(lock)
    # libyaml before 0.2.5 rejects the plain tarball URLs pnpm writes in flow mappings.
    quoted = lock.gsub(/^([ \t]+resolution: \{[^\n]*?tarball: )(https:[^,}'"\s]+)/, "\\1'\\2'")
    # pnpm can emit multiple documents; `safe_load` alone would only read the first.
    Psych.parse_stream(quoted).children.map do |document|
      # Psych silently keeps the last duplicate, hiding the earlier value from these checks.
      duplicated = document.grep(Psych::Nodes::Mapping).any? do |mapping|
        keys = mapping.children.each_slice(2).map { |key, _| key.value if key.is_a?(Psych::Nodes::Scalar) }.compact
        keys.uniq.length != keys.length
      end
      raise Psych::Exception, 'Duplicate mapping key.' if duplicated

      stream = Psych::Nodes::Stream.new
      stream.children << document
      YAML.safe_load(stream.to_yaml)
    end
  end

  def self.direct_versions(lock)
    lock_documents(lock).each_with_object({}) do |document, versions|
      document.fetch('importers', {}).each do |path, importer|
        SECTIONS.each do |section|
          importer.fetch(section, {}).each do |name, dependency|
            versions[[path, section, name]] = dependency.fetch('version').split('(', 2).first
          end
        end
      end
    end
  end

  def self.manifest_rejection(path, before, after)
    old_manifest, new_manifest = [before, after].map { |content| JSON.parse(content) }
    only_ranges = (old_manifest.keys | new_manifest.keys).all? do |key|
      old, new = old_manifest[key], new_manifest[key]
      # Compare serialized values: key order is meaningful in fields such as `exports`.
      next true if JSON.generate([old]) == JSON.generate([new])
      next false unless RANGE_SECTIONS.include?(key) && old.is_a?(Hash) && new.is_a?(Hash) && old.keys.sort == new.keys.sort

      new.all? { |name, range| range == old[name] || (range.is_a?(String) && RANGE.match?(range)) }
    end
    "`#{path}` changes more than the version ranges of existing dependencies." unless only_ranges
  rescue JSON::ParserError
    "`#{path}` could not be parsed as JSON."
  end

  def self.resolutions(lock)
    lock_documents(lock).each_with_object({}) do |document, entries|
      document.fetch('packages', {}).each { |key, package| (entries[key] ||= []) << package['resolution'] }
    end
  end

  # New entries must resolve by name and version from a registry, verified by integrity.
  def self.registry_resolution?(key, resolution)
    package = REGISTRY_KEY.match(key)
    return false unless package && resolution.is_a?(Hash) && INTEGRITY.match?(resolution['integrity'].to_s)
    return true if resolution.keys == ['integrity']

    name, version = package.captures
    resolution.keys.sort == %w[integrity tarball] && name.start_with?('@grasdouble/') &&
      resolution['tarball'].to_s.match?(%r{\Ahttps://npm\.pkg\.github\.com/download/#{Regexp.escape(name)}/#{Regexp.escape(version)}/\h+\z})
  end

  def self.resolution_rejection(parent_lock, head_lock)
    before = resolutions(parent_lock)
    resolutions(head_lock).each do |key, values|
      (values - before.fetch(key, [])).each do |resolution|
        return "The lockfile changes how `#{key}` is resolved." if before.key?(key) || !registry_resolution?(key, resolution)
      end
    end
    nil
  rescue Psych::Exception
    'The lockfile could not be parsed as YAML.'
  end

  def self.version_rejection(updates, parent_lock, head_lock)
    direct_updates = updates.is_a?(Array) && !updates.empty? && updates.all? do |update|
      update['dependency-name'].is_a?(String) && DIRECT_TYPES.include?(update['dependency-type'])
    end
    return 'Dependabot metadata must identify updates to direct production or development dependencies.' unless direct_updates

    before = direct_versions(parent_lock)
    after = direct_versions(head_lock)
    changed = (before.keys | after.keys).select { |key| before[key] != after[key] }
    unless changed.map(&:last).uniq.sort == updates.map { |update| update.fetch('dependency-name') }.uniq.sort
      return 'The direct dependency changes in the lockfile do not match the updates declared by Dependabot.'
    end

    changed.each do |key|
      from, to = before[key], after[key]
      return 'Every updated dependency must resolve to a stable version before and after the change.' unless VERSION.match?(from) && VERSION.match?(to)

      old_version = from.split('.').map(&:to_i)
      new_version = to.split('.').map(&:to_i)
      return "`#{from}` → `#{to}` changes the major version." if old_version.first != new_version.first
      if old_version.first.zero? && old_version[1] != new_version[1]
        return "`#{from}` → `#{to}` is not eligible: only patch updates are allowed for `0.x` dependencies."
      end
      return "`#{from}` → `#{to}` is not a version upgrade." unless (old_version <=> new_version).negative?
    end
    nil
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

  def self.update_rejection(repository, pr, base, sha, policy)
    number = pr.fetch('number')
    actions = pr.dig('head', 'ref').start_with?(DependabotActions::BRANCH_PREFIX)
    unless target?(pr, repository)
      return actions ? 'GitHub Actions updates are not enabled for this repository.' : 'This dependency ecosystem is not enabled for automatic approval.'
    end

    count = pr.fetch('commits')
    if actions
      return "This PR contains #{count} commits; GitHub Actions updates require exactly one signed Dependabot commit." unless count == 1
    elsif !(1..2).cover?(count)
      return "This PR contains #{count} commits; npm updates allow one signed Dependabot commit and at most one generated Changeset commit."
    end
    commits = api(repository, "pulls/#{number}/commits").map { |commit| api(repository, "commits/#{commit.fetch('sha')}") }
    changed_files = pr.fetch('changed_files')
    if actions
      return DependabotActions.rejection_reason(commits, base, sha, changed_files, allowlist: policy.fetch('actions'),
                                               load_workflow: ->(file, ref) { raw_file(repository, file, ref) })
    end

    reason = dependency_commit_rejection(commits, base, sha, number, changed_files,
                                         extra_manifests: policy.fetch('extra_manifests', []),
                                         no_bump_manifests: policy.fetch('no_bump_manifests', []))
    return reason if reason

    commits.first.fetch('files').each do |file|
      path = file.fetch('filename')
      next if path == 'pnpm-lock.yaml'

      reason = manifest_rejection(path, raw_file(repository, path, base), raw_file(repository, path, sha))
      return reason if reason
    end
    parent_lock = raw_lock(repository, base)
    head_lock = raw_lock(repository, sha)
    # Resolutions first: it reports unreadable lockfiles before versions are compared.
    resolution_rejection(parent_lock, head_lock) || version_rejection(metadata(commits.first), parent_lock, head_lock)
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
    reason = update_rejection(repository, pr, base, sha, policy)
    if reason && api(repository, "compare/#{base}...#{sha}?per_page=1").fetch('behind_by') != 0
      return puts "#{repository}##{number} is not up to date with #{branch}."
    end

    current = api(repository, path)
    return unless dependabot_pr?(current, repository) && current.dig('head', 'sha') == sha
    return unless branch_head(repository, branch) == base
    state = review_state(repository, number)
    if needs_approval?(state, sha)
      if reason
        puts "#{repository}##{number} needs human review: #{reason}"
        mark_human_review_needed(repository, number, sha, reason) unless human_review_label?(current)
        return
      end

      review = api(repository, "#{path}/reviews", '-X', 'POST', '-f', 'event=APPROVE', '-f', "commit_id=#{sha}",
                   '-f', 'body=Automated approval: required CI checks passed for this eligible Dependabot revision.')
      unless review.values_at('state', 'commit_id') == ['APPROVED', sha] && review.dig('user', 'id') == BOT_ID
        abort 'GitHub did not record the expected app approval.'
      end

      puts "#{BOT} approved commit #{sha} for #{repository}##{number}."
    elsif reason || !approved_head?(state, sha)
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

  def self.mark_human_review_needed(repository, number, sha, reason)
    labels = api(repository, 'labels?per_page=100', '--paginate', '--slurp').flatten(1)
    unless labels.any? { |label| label.fetch('name').casecmp?(HUMAN_REVIEW_LABEL) }
      api(repository, 'labels', '-X', 'POST', '-f', "name=#{HUMAN_REVIEW_LABEL}", '-f', 'color=fbca04',
          '-f', 'description=Dependabot update outside the automatic approval policy')
    end
    body = "**Human review needed.** #{reason}\n\nEvaluated commit: `#{sha}`."
    api(repository, "issues/#{number}/comments", '-X', 'POST', '-f', "body=#{body}")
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
