require_relative 'dependabot_reviewer'

module DependabotMerge
  Policy = DependabotReviewer

  def self.approved?(state, sha, policy)
    return false unless state.values_at('headRefOid', 'reviewDecision', 'mergeStateStatus') == [sha, 'APPROVED', 'CLEAN']

    reviews = state.fetch('latestOpinionatedReviews')
    return false if reviews.dig('pageInfo', 'hasNextPage')

    reviews.fetch('nodes').any? do |review|
      next false unless review['state'] == 'APPROVED' && review['authorCanPushToRepository'] == true

      author = review['author']
      next false unless author

      (author['id'] == Policy::BOT_NODE_ID && review.dig('commit', 'oid') == sha) ||
        (policy['human_reviews'] && author['__typename'] == 'User')
    end
  end

  def self.run(repository, ref)
    policy = Policy::REPOSITORIES.fetch(repository)
    branch = policy.fetch('branch')
    return unless ref == "refs/heads/#{branch}"
    return unless Policy.rules_match?(repository, policy)

    Policy.open_pulls(repository, branch).each do |candidate|
      next unless Policy.target?(candidate, repository)

      merged_sha = merge(repository, candidate.fetch('number'), policy)
      return merged_sha if merged_sha
    end
    nil
  end

  def self.merge(repository, number, policy)
    path = "pulls/#{number}"
    pr = Policy.api(repository, path)
    return unless Policy.target?(pr, repository) && (1..2).cover?(pr['commits'])

    sha = pr.dig('head', 'sha')
    return unless approved?(Policy.review_state(repository, number), sha, policy)
    return unless Policy.required_checks_passed?(repository, sha, policy.fetch('required_checks'))

    branch = policy.fetch('branch')
    base = Policy.branch_head(repository, branch)
    return if Policy.update_rejection(repository, pr, base, sha, policy)

    current = Policy.api(repository, path)
    return unless Policy.target?(current, repository) && current.dig('head', 'sha') == sha
    return unless Policy.branch_head(repository, branch) == base
    return unless approved?(Policy.review_state(repository, number), sha, policy)

    result = Policy.api(repository, "#{path}/merge", '-X', 'PUT', '-f', "sha=#{sha}", '-f', 'merge_method=squash')
    abort "GitHub did not merge #{repository}##{number} at #{sha}." unless result['merged'] == true && result['sha']

    puts "Merged reviewed and validated commit #{sha} for #{repository}##{number}."
    result.fetch('sha')
  end
end

if $PROGRAM_NAME == __FILE__
  sha = DependabotMerge.run(ENV.fetch('GITHUB_REPOSITORY'), ENV.fetch('GITHUB_REF'))
  File.open(ENV.fetch('GITHUB_OUTPUT'), 'a') { |file| file.puts "merged-sha=#{sha}" } if sha
end
