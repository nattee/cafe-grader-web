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

  def self.pool?(submission, _dataset, settings: nil)
    return false unless Job.pool_schema?

    s = settings || self.settings
    return false unless submission.id % 100 < s.pool_share
    return false unless s.languages.empty? || s.languages.include?(submission.language.name)
    return false unless s.problem_ids.empty? || s.problem_ids.include?(submission.problem_id)

    true
  end

  # T15 / T15a: a waiting `grade` job goes back to the legacy path. With
  # `locked: true` the caller already holds the row lock inside a transaction
  # (Task 10's T13); otherwise the row is locked here, skipping a row someone
  # else holds. Returns false unless the job is still `wait`, not shadow and
  # of kind `grade`. Every check comes before any write.
  def self.convert_to_legacy!(job, result: CONVERTED_RESULT, locked: false)
    Job.transaction do
      row = locked ? job : Job.lock('FOR UPDATE SKIP LOCKED').find_by(id: job.id)
      next false unless row && row.wait? && !row.shadow && row.jt_grade?

      submission = Submission.find_by(id: row.arg)
      unless submission
        row.update!(status: :error, result: 'submission no longer exists')
        next true
      end
      dataset = Dataset.find_by(id: row.dataset_id) || submission.problem&.live_dataset
      unless dataset
        row.update!(status: :error, result: 'no dataset to grade against')
        next true
      end

      row.update!(status: :error, result: result)
      submission.add_judge_job(dataset, row.priority, route: :legacy)
      true
    end
  end

  # After a change of the dial: every waiting, non-shadow `grade` job whose
  # submission the settings no longer select is converted. A failing job is
  # logged and the run goes on. Returns { converted:, failed: }.
  def self.reconcile!
    counts = { converted: 0, failed: 0 }
    return counts unless Job.pool_schema?

    current = settings
    Job.where(job_type: :grade, status: :wait, shadow: false).select(:id, :arg, :dataset_id, :priority).find_each do |job|
      submission = Submission.find_by(id: job.arg)
      next if submission && pool?(submission, nil, settings: current)

      counts[:converted] += 1 if convert_to_legacy!(job)
    rescue StandardError => e
      counts[:failed] += 1
      Rails.logger.warn "judge pool: reconcile could not convert job #{job.id}: #{e.class}: #{e.message}"
    end
    counts
  end
end
