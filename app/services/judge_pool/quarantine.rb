module JudgePool
  # A dataset that keeps breaking jobs is quarantined: its `grade` jobs wait,
  # unclaimable (the claim filters on `judge_quarantined_at`), until staff
  # release it (spec 7.6, 7.8 T11, T19).
  #
  # Both writes are ONE guarded statement, never `dataset.update!` (that runs
  # the dataset's validations and `before_validation` callbacks and can fail),
  # and write their audit row only when the statement changed a row. Neither
  # takes a job or worker lock: call them outside any job transaction.
  module Quarantine
    REASON_LIMIT = 255
    WINDOW = 10.minutes
    THRESHOLD = 3
    REPORTS_PER_DATASET = 3
    LIST_MAX = 100
    REPORT_DAYS = 7

    # True when this call quarantined the dataset; the first reason wins, a
    # second call changes nothing and writes no audit row.
    def self.set!(dataset, reason:, note:)
      now = Time.current
      cut = reason.to_s[0, REASON_LIMIT]
      changed = Dataset.where(id: dataset.id, judge_quarantined_at: nil)
                       .update_all(judge_quarantined_at: now, judge_quarantine_reason: cut)
      return false if changed.zero?

      AuditLog.record!(auditable: dataset, action: 'judge_quarantine',
                       object_changes: { 'judge_quarantined_at' => [nil, now.iso8601],
                                         'judge_quarantine_reason' => [nil, cut],
                                         'note' => [nil, note] })
      true
    end

    # T19. The dataset's waiting jobs need no change: the claim reads the
    # column. The actor is `Current.user` (picked up by AuditLog.record!).
    def self.release!(dataset)
      old = Dataset.where(id: dataset.id).where.not(judge_quarantined_at: nil).pick(:judge_quarantine_reason)
      changed = Dataset.where(id: dataset.id).where.not(judge_quarantined_at: nil)
                       .update_all(judge_quarantined_at: nil, judge_quarantine_reason: nil)
      return false if changed.zero?

      AuditLog.record!(auditable: dataset, action: 'judge_quarantine_release',
                       object_changes: { 'reason' => [old, nil] })
      true
    end

    # After a job-domain fault (T9, T14), once the job's transaction has
    # committed. Quarantines when `failed` or `swept` events of this class exist
    # for at least THRESHOLD different jobs of the dataset within WINDOW (this
    # job included). Returns true when it quarantined.
    # `job` may be a job (anything with #dataset_id) or the dataset id.
    def self.escalate!(job, failure_class)
      dataset_id = job.respond_to?(:dataset_id) ? job.dataset_id : job
      return false if dataset_id.nil?

      n = recent_fault_jobs(dataset_id, failure_class)
      return false if n < THRESHOLD

      dataset = Dataset.find_by(id: dataset_id)
      return false unless dataset

      set!(dataset, reason: "#{THRESHOLD} jobs failed with #{failure_class} within #{WINDOW.in_minutes.to_i} minutes",
                    note: 'automatic: fault escalation')
    end

    # ONE query, driven by index_judge_job_events_on_event_type_and_at (range on
    # event_type IN (...) AND at >= ?); `judge_job_events` has no dataset column,
    # so the few recent rows are joined to `jobs` by primary key. The class is
    # read from the JSON payload in SQL.
    # SELECT COUNT(DISTINCT e.job_id) FROM judge_job_events e
    #   JOIN jobs ON jobs.id = e.job_id
    #  WHERE e.event_type IN ('failed','swept') AND e.at >= ?
    #    AND jobs.dataset_id = ? AND JSON_UNQUOTE(JSON_EXTRACT(e.payload, '$.class')) = ?
    def self.recent_fault_jobs(dataset_id, failure_class, now: Time.current)
      fault_events(dataset_id, now - WINDOW, %w[failed swept])
                   .where("JSON_UNQUOTE(JSON_EXTRACT(judge_job_events.payload, '$.class')) = ?", failure_class.to_s)
                   .distinct.count('judge_job_events.job_id')
    end

    # Recent events of the given types of one dataset's jobs. The event columns
    # come first so the (event_type, at) index drives; `jobs` is joined by id.
    def self.fault_events(dataset_id, since, types)
      JudgeJobEvent.where(event_type: types).where('judge_job_events.at >= ?', since)
                   .joins('JOIN jobs ON jobs.id = judge_job_events.job_id')
                   .where(jobs: { dataset_id: dataset_id, shadow: false })
    end

    # For the Graders page: [{dataset:, since:, reason:, waiting:, reports:}],
    # oldest quarantine first, at most LIST_MAX datasets. `waiting` is the count of the dataset's waiting
    # `grade` jobs; `reports` its last three failure reports (the payload of
    # the newest `failed` events of its jobs in the last 7 days).
    def self.list
      datasets = Dataset.where.not(judge_quarantined_at: nil).order(:judge_quarantined_at, :id).limit(LIST_MAX).to_a
      return [] if datasets.empty?

      waiting = Job.where(status: :wait, job_type: :grade, dataset_id: datasets.map(&:id)).group(:dataset_id).count
      datasets.map do |ds|
        reports = fault_events(ds.id, REPORT_DAYS.days.ago, 'failed')
                               .order('judge_job_events.id DESC').limit(REPORTS_PER_DATASET)
                               .pluck('judge_job_events.job_id', 'judge_job_events.at', 'judge_job_events.payload')
                               .map { |job_id, at, payload| { job_id: job_id, at: at, report: payload } }
        { dataset: ds, since: ds.judge_quarantined_at, reason: ds.judge_quarantine_reason,
          waiting: waiting[ds.id] || 0, reports: reports }
      end
    end
  end
end
