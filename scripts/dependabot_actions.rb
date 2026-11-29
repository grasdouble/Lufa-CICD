require 'json'
require 'net/http'
require 'psych'

module DependabotActions
  REPOSITORY = 'grasdouble/Lufa-Design-System'.freeze
  BRANCH_PREFIX = 'dependabot/github_actions/'.freeze
  ALLOWED_USES = {
    '.github/workflows/codeql.yml' => %w[github/codeql-action/init github/codeql-action/analyze].freeze,
    '.github/workflows/ds-tools-docusaurus-update-changelog-docs.yml' => %w[peter-evans/create-pull-request].freeze
  }.freeze
  VERSION = /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/
  USES = %r{\A( *(?:- +)?uses: +)([\w.-]+/[\w.-]+(?:/[\w.-]+)*)@([a-f0-9]{40})( *(?:\#[^\r\n]*)?\r?\n?)\z}
  UPDATE = /\AUpdates `([^`]+)` from (\S+) to (\S+)\n?\z/

  def self.eligible?(commits, base, head, changed_files, load_workflow:, tag_sha: method(:public_tag_sha))
    return false unless commits.length == 1

    commit = commits.first
    return false unless commit['sha'] == head && commit.dig('author', 'login') == 'dependabot[bot]' &&
                        commit.dig('commit', 'verification', 'verified') == true &&
                        commit.fetch('parents').map { |parent| parent['sha'] } == [base]

    files = commit.fetch('files')
    return false unless files.length == changed_files && !files.empty? && files.all? do |file|
      file['status'] == 'modified' && ALLOWED_USES.key?(file['filename'])
    end

    versions = patch_versions(commit.dig('commit', 'message'))
    return false unless versions && !versions.empty?

    pins = {}
    files.each do |file|
      path = file.fetch('filename')
      before = load_workflow.call(path, base)
      after = load_workflow.call(path, head)
      changes = changed_pins(before, after, ALLOWED_USES.fetch(path))
      return false unless changes && !changes.empty?

      changes.each do |name, old_sha, new_sha|
        pair = [old_sha, new_sha]
        return false if pins.key?(name) && pins[name] != pair

        pins[name] = pair
      end
    end
    return false unless pins.keys.sort == versions.keys.sort

    tags = {}
    pins.all? do |name, shas|
      upstream = name.split('/', 3).first(2).join('/')
      versions.fetch(name).zip(shas).all? do |version, sha|
        key = [upstream, version]
        tags[key] = tag_sha.call(upstream, version) unless tags.key?(key)
        tags[key] == sha
      end
    end
  rescue Psych::SyntaxError
    false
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
