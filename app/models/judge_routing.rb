# Which submissions are graded by a judge worker (a `grade` job) and which by
# a legacy grader process (the compile / evaluate / score chain).
#
# The settings are read from the table on every call, never through
# GraderConfiguration.get: that cache is per process and only a web request
# refreshes it, while the web processes and the legacy graders are separate
# processes, so a cached dial would go stale.
module JudgeRouting
  KEYS = %w[judge.pool_share judge.pool_languages judge.pool_problems judge.shadow_share].freeze
  CONVERTED_RESULT = 'converted to legacy'.freeze

  Settings = Data.define(:pool_share, :languages, :problem_ids, :shadow_share)

  def self.settings
    values = GraderConfiguration.where(key: KEYS).pluck(:key, :value).to_h
    Settings.new(pool_share: share(values['judge.pool_share']),
                 languages: list(values['judge.pool_languages']),
                 problem_ids: list(values['judge.pool_problems']).filter_map { |v| Integer(v, exception: false) },
                 shadow_share: share(values['judge.shadow_share']))
  end

  # A missing key, or a value that is not a whole number from 0 to 100, is 0.
  def self.share(raw)
    n = Integer(raw.to_s.strip, 10, exception: false)
    n && n.between?(0, 100) ? n : 0
  end

  def self.list(raw)
    raw.to_s.split(',').map(&:strip).reject(&:empty?)
  end

  def self.pool?(submission, _dataset)
    return false unless Job.pool_schema?

    s = settings
    return false unless submission.id % 100 < s.pool_share
    return false unless s.languages.empty? || s.languages.include?(submission.language.name)
    return false unless s.problem_ids.empty? || s.problem_ids.include?(submission.problem_id)

    true
  end

  # T15 / T15a: a waiting `grade` job goes back to the legacy path. With
  # `locked: true` the caller already holds the row lock inside a transaction
  # (Task 10's T13); otherwise the row is locked here, skipping a row someone
  # else holds. Returns false unless the job is still `wait`, not shadow and
  # of kind `grade`.
  def self.convert_to_legacy!(job, result: CONVERTED_RESULT, locked: false)
    Job.transaction do
      row = locked ? job : Job.lock('FOR UPDATE SKIP LOCKED').find_by(id: job.id)
      next false unless row && row.wait? && !row.shadow && row.jt_grade?

      row.update!(status: :error, result: result)
      submission = Submission.find_by(id: row.arg)
      dataset = Dataset.find_by(id: row.dataset_id)
      submission.add_judge_job(dataset, row.priority, route: :legacy) if submission && dataset
      true
    end
  end

  # After a change of the dial: every waiting, non-shadow `grade` job whose
  # submission the settings no longer select is converted. Returns the count.
  def self.reconcile!
    return 0 unless Job.pool_schema?

    count = 0
    Job.where(job_type: :grade, status: :wait, shadow: false).find_each do |job|
      submission = Submission.find_by(id: job.arg)
      dataset = Dataset.find_by(id: job.dataset_id)
      next unless submission && dataset
      next if pool?(submission, dataset)

      count += 1 if convert_to_legacy!(job)
    end
    count
  end
end
