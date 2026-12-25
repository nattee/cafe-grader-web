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

  # A whole number from 0 to 100, written plainly: one or two digits, or 100
  # (surrounding spaces allowed).
  SHARE_FORMAT = /\A(100|\d{1,2})\z/

  def self.valid_share?(raw) = SHARE_FORMAT.match?(raw.to_s.strip)

  # A missing key, or a value that is not valid_share?, is 0 ("007", "+5" and
  # "1_0" too: the settings page warns about exactly the values read as 0).
  def self.share(raw)
    valid_share?(raw) ? raw.to_s.strip.to_i : 0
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

  # Selected for a shadow grading beside the legacy grade (spec 7.2). `settings`
  # are the ones the caller has read already: no query here.
  def self.shadow?(submission, settings:)
    Job.pool_schema? && settings.shadow_share > 0 && submission.id % 100 < settings.shadow_share
  end

  NO_DATASET_FOR_USER = 'This problem has no dataset to grade against; please ask the staff.'.freeze

  # T15 / T15a: a waiting `grade` job goes back to the legacy path. With
  # `locked: true` the caller already holds the row lock inside a transaction
  # (Task 10's T13); otherwise the row is locked here, skipping a row someone
  # else holds (and read without its envelope). Returns false unless the job is
  # still `wait`, not shadow and of kind `grade`. Every check comes before any
  # write. A job it ends gets a `converted` event (`reason` and `worker` go on
  # it) in the same transaction.
  def self.convert_to_legacy!(job, result: CONVERTED_RESULT, locked: false, reason: 'dial', worker: nil)
    Job.transaction do
      row = locked ? job : Job.lock('FOR UPDATE SKIP LOCKED').select(Job.column_names - %w[envelope]).find_by(id: job.id)
      next false unless row && row.wait? && !row.shadow && row.jt_grade?

      submission = Submission.find_by(id: row.arg)
      dataset = submission && (Dataset.find_by(id: row.dataset_id) || submission.problem&.live_dataset)
      payload = { reason: reason }
      if submission.nil?
        row.update!(status: :error, result: 'submission no longer exists')
        payload[:result] = row.result
      elsif dataset.nil?
        row.update!(status: :error, result: 'no dataset to grade against')
        submission.set_grading_error(NO_DATASET_FOR_USER)
        payload[:result] = row.result
      else
        row.update!(status: :error, result: result)
        submission.add_judge_job(dataset, row.priority, route: :legacy)
      end
      JudgeJobEvent.append!(row, type: 'converted', worker: worker, payload: payload) if JudgeJobEvent.table_present?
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

      counts[:converted] += 1 if convert_to_legacy!(job, reason: 'dial')
    rescue StandardError => e
      counts[:failed] += 1
      Rails.logger.warn "judge pool: reconcile could not convert job #{job.id}: #{e.class}: #{e.message}"
    end
    counts
  end

  UNCLAIMABLE_AFTER = 5.minutes
  UNCLAIMABLE_SCAN = 1_000
  SEND_TO_LEGACY_MAX = 1_000

  # Waiting non-shadow `grade` jobs older than 5 minutes (by created_at) that
  # no usable worker could take: `requires` is not a subset of the capabilities
  # of any worker that is live, not revoked and not paused. Grouped by
  # `requires`: [{requires: [String], count:, job_ids: [Integer]}].
  # A job with no `requires` is claimable by any usable worker, so with no
  # usable worker at all every such job is listed (group `requires: []`).
  # Bounded: at most UNCLAIMABLE_SCAN job ids (the oldest first) are looked at.
  def self.unclaimable(now: Time.current)
    return [] unless Job.pool_schema?

    # the 5 minutes run from the job's created_at: a requeued old job counts as old.
    # A job of a quarantined dataset is never listed (the quarantine list owns it).
    rows = Job.where(status: :wait, job_type: :grade, shadow: false)
              .where('jobs.created_at < ?', now - UNCLAIMABLE_AFTER)
              .where('NOT EXISTS (SELECT 1 FROM datasets WHERE datasets.id = jobs.dataset_id AND datasets.judge_quarantined_at IS NOT NULL)')
              .order(:id).limit(UNCLAIMABLE_SCAN).pluck(:id, :requires)
    return [] if rows.empty?

    usable = JudgeWorker.active.select { |w| w.can_take_grade_jobs?(now) }.map { |w| Array(w.capabilities).map(&:to_s) }
    groups = {}
    rows.each do |id, requires|
      req = Array(requires).map(&:to_s).uniq.sort
      next if usable.any? { |caps| (req - caps).empty? }
      (groups[req] ||= []) << id
    end
    groups.map { |req, ids| { requires: req, count: ids.size, job_ids: ids } }
  end

  # T15a: each job goes through convert_to_legacy! (its own locked
  # transaction; a job no longer waiting is skipped and not counted). `jobs`
  # are ids or records, at most SEND_TO_LEGACY_MAX are taken. One audit row
  # when any job was converted. Returns the number converted.
  def self.send_to_legacy!(jobs)
    all = Array(jobs).map { |j| j.respond_to?(:id) ? j.id : j.to_i }.uniq
    ids = all.first(SEND_TO_LEGACY_MAX)
    converted = []
    requires = []
    failed = 0
    first = nil
    # ids and `requires` only: convert_to_legacy! re-locks and re-reads the row
    Job.where(id: ids).order(:id).select(:id, :requires).each do |job|
      first ||= job
      req = Array(job.requires).map(&:to_s)
      if convert_to_legacy!(job, reason: 'send_to_legacy')
        converted << job
        requires |= req
      end
    rescue StandardError => e
      failed += 1
      Rails.logger.warn "judge pool: send_to_legacy could not convert job #{job.id}: #{e.class}: #{e.message.to_s.truncate(200)}"
    end
    return 0 if converted.empty? && failed.zero?

    changes = { 'converted_count' => [nil, converted.size], 'requires' => [nil, requires.sort] }
    changes['failed_count'] = [nil, failed] if failed > 0
    changes['truncated_from'] = [nil, all.size] if all.size > ids.size
    changes['actor'] = [nil, 'console'] unless Current.user
    # `auditable:` must respond to #id; a console call has no Current.user, so
    # the first converted job, else the first job looked at, stands in
    # (AuditLog.record! cannot take nil).
    auditable = Current.user || converted.first || first
    AuditLog.record!(auditable: auditable, action: 'send_to_legacy', object_changes: changes) if auditable
    converted.size
  end
end
