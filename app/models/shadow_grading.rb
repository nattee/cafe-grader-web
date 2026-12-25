# The pool's grading of a submission the LEGACY path grades for real (spec 7.1,
# 7.2 "the shadow path is separate"). The result lives here, never on the
# submission or its evaluations, and is compared with the live result once both
# are final.
#
# THE ONE RULE: nothing in this class (or in a shadow job's other code) may
# change the live submission, its evaluations or its live jobs, and a failure
# here may never fail or delay the live grading. Every entry point that the
# legacy path calls (`enqueue`, `diff_pending_for`) therefore rescues
# StandardError, and runs only on a database that has the table.
class ShadowGrading < ApplicationRecord
  STATUSES = %w[pending graded failed superseded].freeze
  VERDICTS = %w[same benign timing mismatch structural].freeze
  # the live result of these is "no compile", "grading error", "graded"
  SEVERITY = %w[exact benign timing mismatch structural].freeze
  CARD_DAYS = 7
  CARD_LIST_LIMIT = 50
  COMPILE_ERROR_COMMENT = 'Compilation error'.freeze

  enum :status, STATUSES.index_by(&:itself), default: 'pending'
  validates :diff_verdict, inclusion: { in: VERDICTS }, allow_nil: true

  # True once the table exists. A legacy judge host may run this code before its
  # web host has migrated. Only `true` is memoised (as JudgeTaskRun does): a host
  # that migrates later starts to work without a restart. The hook's guard asks
  # Job.pool_schema? first, which is memoised and false on an unmigrated host, so
  # the probe is not paid on every final-status save there.
  def self.table_present?
    return true if @table_present
    @table_present = connection.data_source_exists?(table_name)
  rescue StandardError => e
    Rails.logger.warn("[ShadowGrading] table lookup failed: #{e.class}")
    false
  end

  # The one guard of every call from the legacy path: the pool columns and
  # this table exist. Memoised, so it costs no query after the first call.
  def self.usable?
    Job.pool_schema? && table_present?
  end

  # T2. Called by Submission#add_judge_job AFTER the live transaction has
  # committed, next to a LEGACY compile job only. Builds its own envelope and
  # its own job, never calls add_judge_job. Returns the row, or nil: no share,
  # not selected, no table, an envelope that cannot be built, or any error
  # (logged as one warn line). Never raises.
  def self.enqueue(submission, dataset, live_job, settings:)
    return nil unless live_job&.persisted? && live_job.jt_compile? && dataset && settings
    return nil unless JudgeRouting.shadow?(submission, settings: settings) && usable?

    # the live generation must still be the submission's current one (a fresh read)
    return nil unless Submission.where(id: submission.id).pick(:current_job_id) == live_job.id

    priority = live_job.priority.to_i - 1
    envelope = JudgePool::EnvelopeStore.build(submission, dataset, priority: priority)
    envelope['job']['shadow'] = true
    transaction do
      job = Job.add_grade_job(submission, dataset, priority, envelope: envelope, shadow: true)
      create!(submission_id: submission.id, job_id: job.id, live_job_id: live_job.id, status: 'pending')
    end
  rescue StandardError => e
    Rails.logger.warn("[ShadowGrading] no shadow for submission #{submission&.id}: #{e.class}: #{e.message.to_s.truncate(200)}")
    nil
  end

  # Called by add_judge_job after the live transaction committed. Rescued as a
  # whole: nothing here may fail the live grading.
  def self.after_live_generation(submission, dataset, live_job, settings:)
    return unless usable?
    # two overlapping add_judge_job calls: only the generation that is still the
    # current one does this (the newer one's own callback does it for itself)
    return unless Submission.where(id: submission.id).pick(:current_job_id) == live_job.id
    supersede_for!(submission.id)
    enqueue(submission, dataset, live_job, settings: settings) if settings
  rescue StandardError => e
    Rails.logger.warn("[ShadowGrading] after-commit work for submission #{submission&.id} failed: #{e.class}: #{e.message.to_s.truncate(200)}")
    nil
  end

  # T16: the shadow rows of the generation being replaced are over (one read,
  # one update). A graded row that was never diffed is over with its generation
  # too. By primary key (ids from a plain read, the conditions applied again):
  # an UPDATE by submission_id would take next-key locks on its index.
  def self.supersede_for!(submission_id)
    ids = where(submission_id: submission_id, diff_verdict: nil, status: %w[pending graded]).pluck(:id)
    return 0 if ids.empty?
    where(id: ids, diff_verdict: nil, status: %w[pending graded])
      .update_all(status: 'superseded', updated_at: Time.current)
  end

  # From the submission's after-commit when its status became a final one.
  # One indexed query; never raises.
  def self.diff_pending_for(submission_id)
    return unless usable?
    where(submission_id: submission_id, status: 'graded', diff_verdict: nil).each do |row|
      row.diff_if_ready!
    rescue StandardError => e
      Rails.logger.warn("[ShadowGrading] diff of row #{row.id} failed: #{e.class}: #{e.message.to_s.truncate(200)}")
    end
  rescue StandardError => e
    Rails.logger.warn("[ShadowGrading] diff_pending_for #{submission_id} failed: #{e.class}: #{e.message.to_s.truncate(200)}")
  end

  # The shadow job's row ends `failed` with a report. The caller holds the JOB
  # row locked; the shadow row is locked here (order: job, then shadow row).
  def self.fail_for_job!(job, failure)
    row = lock.find_by(job_id: job.id)
    return unless row && row.pending?
    row.update!(status: 'failed', failure: failure, judge_worker_id: job.judge_worker_id)
  end

  CATCH_UP_AFTER = 2.minutes
  CATCH_UP_LIMIT = 100
  ERROR_SETTLED_AFTER = 1.day

  # Rows graded long enough ago that the diff trigger must have missed them (a
  # legacy grader that started before the migration, a killed process, a lock
  # wait): at most CATCH_UP_LIMIT per run, by id, each rescued. Only rows whose
  # live side can be compared now (a final status that is not a grading error,
  # or a generation that moved on): the others would only be locked again every
  # minute. Served by index_shadow_gradings_on_status_and_diff_verdict.
  # Returns the number looked at.
  def self.catch_up!(now: Time.current, limit: CATCH_UP_LIMIT)
    return 0 unless usable?
    ids = where(status: 'graded', diff_verdict: nil).where('shadow_gradings.updated_at < ?', now - CATCH_UP_AFTER)
          .joins('LEFT JOIN submissions ON submissions.id = shadow_gradings.submission_id')
          .where('submissions.id IS NULL OR NOT (submissions.current_job_id <=> shadow_gradings.live_job_id) OR submissions.status IN (?)',
                 [Submission.statuses[:done], Submission.statuses[:compilation_error]])
          .order(:id).limit(limit).pluck(:id)
    ids.each do |id|
      find_by(id: id)&.diff_if_ready!
    rescue StandardError => e
      Rails.logger.warn("[ShadowGrading] catch-up of row #{id} failed: #{e.class}: #{e.message.to_s.truncate(200)}")
    end
    ids.size
  end

  # Rows older than `older_than` go, in batches. Returns the number deleted.
  # Rows still `pending` whose job ended in an error (a rejudge at share 0 does
  # not mark them, to cost the legacy path no query) become `superseded` first.
  def self.cleanup!(older_than: 90.days, batch: 1_000)
    where(status: 'pending').where(job_id: Job.where(status: :error).select(:id))
      .in_batches(of: batch) { |rel| rel.update_all(status: 'superseded', updated_at: Time.current) }
    where(status: 'pending').where('NOT EXISTS (SELECT 1 FROM jobs WHERE jobs.id = shadow_gradings.job_id)')
      .in_batches(of: batch) { |rel| rel.update_all(status: 'superseded', updated_at: Time.current) }
    settle_errored_live!(batch)
    cutoff = Time.current - older_than
    total = 0
    loop do
      n = where('created_at < ?', cutoff).order(:id).limit(batch).delete_all
      total += n
      break if n < batch
    end
    total
  end

  # A graded row whose live side is still a grading error of the same generation
  # after a day is a result that never came: structural.
  def self.settle_errored_live!(batch)
    loop do
      # a day in grading error: from the live side's graded_at, else from the row's update
      ids = where(status: 'graded', diff_verdict: nil)
            .where('COALESCE(submissions.graded_at, shadow_gradings.updated_at) < ?', Time.current - ERROR_SETTLED_AFTER)
            .joins('JOIN submissions ON submissions.id = shadow_gradings.submission_id')
            .where('submissions.status = ? AND submissions.current_job_id <=> shadow_gradings.live_job_id', Submission.statuses[:grader_error])
            .order(:id).limit(batch).pluck(:id)
      break if ids.empty?
      where(id: ids).update_all(diff_verdict: 'structural', updated_at: Time.current)
      break if ids.size < batch
    end
  end
  private_class_method :settle_errored_live!

  # What the Graders page shows: nil when there is no row in the last 7 days.
  # One grouped query per breakdown and one bounded list; the evaluations JSON
  # is never loaded.
  Card = Data.define(:by_status, :by_verdict, :flagged)

  def self.card(now: Time.current)
    recent = where('created_at >= ?', now - CARD_DAYS.days)
    by_status = recent.group(:status).count
    return nil if by_status.empty?
    by_verdict = recent.where.not(diff_verdict: nil).group(:diff_verdict).count
    flagged = recent.where(diff_verdict: %w[mismatch structural]).order(created_at: :desc, id: :desc).limit(CARD_LIST_LIMIT)
                    .pluck(:id, :submission_id, :job_id, :diff_verdict, :created_at)
                    .map { |id, sid, jid, v, at| { id: id, submission_id: sid, job_id: jid, verdict: v, at: at } }
    Card.new(by_status: by_status, by_verdict: by_verdict, flagged: flagged)
  end

  # Compares this row with the LIVE result as it is stored. Returns the verdict
  # (a Symbol) it stored, :superseded when the live generation moved on, or nil
  # when there is nothing to do yet (not graded, live not final, already done).
  # Called after a commit, by whichever of the two gradings finishes second.
  def diff_if_ready!
    with_lock do
      next nil unless graded? && diff_verdict.nil?
      sub = Submission.find_by(id: submission_id)
      if sub.nil? || sub.current_job_id != live_job_id
        update!(status: 'superseded')
        next :superseded
      end
      next nil unless Submission::GRADING_FINAL_STATUSES.include?(sub.status)

      # a live grading error is not a result to compare with: the row stays
      # graded and undiffed; a later real final status of the same generation
      # (Retry regrades in place) diffs it through the hook
      next nil if sub.status == 'grader_error'

      verdict = compare(sub)
      update!(diff_verdict: verdict)
      verdict.to_sym
    end
  end

  private

  # 'same', 'benign', 'timing', 'mismatch' or 'structural'
  def compare(sub)
    live = sub.status == 'compilation_error' ? :compile_error : :graded
    shadow = compile_ok == false ? :compile_error : :graded
    return 'structural' if live != shadow
    return 'same' if live == :compile_error

    gc = Replay::ReplayDiff.classify(sub.grader_comment, sub.points, grader_comment, points)
    live_rows = Evaluation.where(submission_id: sub.id).pluck(:testcase_id, :result, :score)
                          .map { |id, r, s| { testcase_id: id, result: r, score: s } }
    shadow_rows = (evaluations || {}).map { |id, e| { testcase_id: id.to_i, result: e['result'], score: e['score'] } }
    kinds = Replay::ReplayDiff.classify_testcases(live_rows, shadow_rows).map { |d| d[:kind].to_s }
    worst = ([gc[:verdict].to_s] + kinds).max_by { |k| SEVERITY.index(k) || 0 }
    worst == 'exact' ? 'same' : worst
  end
end
