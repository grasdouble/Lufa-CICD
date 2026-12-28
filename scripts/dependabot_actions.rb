require 'json'
require 'net/http'
require 'psych'

module DependabotActions
  BRANCH_PREFIX = 'dependabot/github_actions/'.freeze
  VERSION = /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/
  USES = %r{\A( *(?:- +)?uses: +)([\w.-]+/[\w.-]+(?:/[\w.-]+)*)@([a-f0-9]{40})( *(?:\#[^\r\n]*)?\r?\n?)\z}
  UPDATE = /\AUpdates `([^`]+)` from (\S+) to (\S+)\n?\z/

  def self.rejection_reason(commits, base, head, changed_files, allowlist:, load_workflow:, tag_sha: method(:public_tag_sha))
    return 'GitHub Actions updates require exactly one signed Dependabot commit.' unless commits.length == 1

    commit = commits.first
    unless commit['sha'] == head && signed_by_dependabot?(commit) && commit.fetch('parents').map { |parent| parent['sha'] } == [base]
      return 'The reviewed revision must be a verified, signed Dependabot commit directly on the current target branch.'
    end

    files = commit.fetch('files')
    allowed_files = files.length == changed_files && !files.empty? && files.all? do |file|
      file['status'] == 'modified' && allowlist.key?(file['filename'])
    end
    return 'The PR must only modify existing workflow files on the repository allowlist.' unless allowed_files

    versions = patch_versions(commit.dig('commit', 'message'))
    return 'Dependabot metadata must identify stable patch upgrades only for GitHub Actions.' unless versions && !versions.empty?

    pins = {}
    files.each do |file|
      path = file.fetch('filename')
      before = load_workflow.call(path, base)
      after = load_workflow.call(path, head)
      changes = changed_pins(before, after, allowlist.fetch(path))
      return 'Workflow changes must be limited to SHA pin updates for existing allowlisted actions.' unless changes && !changes.empty?

      changes.each do |name, old_sha, new_sha|
        pair = [old_sha, new_sha]
        return 'The same action has inconsistent SHA pin changes across workflows.' if pins.key?(name) && pins[name] != pair

        pins[name] = pair
      end
    end
    return 'The actions changed in the workflows do not match the updates declared by Dependabot.' unless pins.keys.sort == versions.keys.sort

    tags = {}
    pins.each do |name, shas|
      upstream = name.split('/', 3).first(2).join('/')
      versions.fetch(name).zip(shas).each do |version, sha|
        key = [upstream, version]
        tags[key] = tag_sha.call(upstream, version) unless tags.key?(key)
        return 'An action pin could not be verified against its official upstream release tag.' unless tags[key] == sha
      end
    end
    nil
  rescue Psych::SyntaxError
    'A workflow could not be parsed as YAML.'
  end

  # `verified` only proves the committer's signature, and anyone can set the author.
  # Real Dependabot commits are created and signed by GitHub (`web-flow`).
  def self.signed_by_dependabot?(commit)
    commit.dig('author', 'login') == 'dependabot[bot]' && commit.dig('committer', 'login') == 'web-flow' &&
      commit.dig('commit', 'verification', 'verified') == true
  end

  def self.patch_versions(message)
    versions = {}
    message.each_line do |line|
      match = UPDATE.match(line)
      next unless match

      name, from, to = match.captures
      return if versions.key?(name) || !VERSION.match?(from) || !VERSION.match?(to)

      old_major, old_minor, old_patch = from.split('.').map(&:to_i)
      major, minor, patch = to.split('.').map(&:to_i)
      return unless major == old_major && minor == old_minor && patch > old_patch

      versions[name] = [from, to]
    end
    versions
  end

  def self.changed_pins(before, after, allowed)
    old_lines = before.lines
    new_lines = after.lines
    return unless old_lines.length == new_lines.length

    step_uses = step_uses_by_line(before)
    changes = []
    old_lines.each_with_index do |line, index|
      next if line == new_lines[index]

      old = USES.match(line)
      new = USES.match(new_lines[index])
      return unless old && new && allowed.include?(old[2]) && step_uses[index] == "#{old[2]}@#{old[3]}"
      return unless old.values_at(1, 2, 4) == new.values_at(1, 2, 4)

      changes << [old[2], old[3], new[3]]
    end
    changes
  end

  def self.step_uses_by_line(source)
    documents = Psych.parse_stream(source).children
    return {} unless documents.length == 1

    jobs = mapping_value(documents.first.root, 'jobs')
    return {} unless jobs.is_a?(Psych::Nodes::Mapping)

    uses = {}
    jobs.children.each_slice(2) do |_, job|
      steps = mapping_value(job, 'steps')
      next unless steps.is_a?(Psych::Nodes::Sequence)

      steps.children.each do |step|
        value = mapping_value(step, 'uses')
        uses[value.start_line] = value.value if value.is_a?(Psych::Nodes::Scalar) && value.plain
      end
    end
    uses
  end

  def self.mapping_value(node, name)
    return unless node.is_a?(Psych::Nodes::Mapping)

    matches = node.children.each_slice(2).select { |key, _| key.is_a?(Psych::Nodes::Scalar) && key.value == name }
    matches.first.last if matches.length == 1
  end

  def self.public_tag_sha(repository, version)
    # The installation token is scoped to the PR repository; upstream tags are public.
    url = URI("https://api.github.com/repos/#{repository}/commits/refs%2Ftags%2Fv#{version}")
    response = Net::HTTP.start(url.host, url.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
      http.get(url.request_uri, 'Accept' => 'application/vnd.github+json', 'User-Agent' => 'Lufa-CICD-Dependabot-reviewer')
    end
    return if response.code == '404'
    raise "Unable to resolve #{repository}@v#{version}: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body).fetch('sha')
  end
end
