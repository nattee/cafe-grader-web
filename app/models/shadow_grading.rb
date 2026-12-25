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
  # web host has migrated. Memoised per process; a failed lookup is not memoised.
  def self.table_present?
    return @table_present if defined?(@table_present)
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

  # Inside the live transaction of add_judge_job (T16): the shadow rows of the
  # generation being replaced are over. ONE update, guarded by the caller.
  # A graded row that was never diffed is over with its generation too.
  def self.supersede_for!(submission_id)
    where(submission_id: submission_id, diff_verdict: nil, status: %w[pending graded])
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

  # Rows older than `older_than` go, in batches. Returns the number deleted.
  # Rows still `pending` whose job ended in an error (a rejudge at share 0 does
  # not mark them, to cost the legacy path no query) become `superseded` first.
  def self.cleanup!(older_than: 90.days, batch: 1_000)
    where(status: 'pending').where(job_id: Job.where(status: :error).select(:id))
      .in_batches(of: batch) { |rel| rel.update_all(status: 'superseded', updated_at: Time.current) }
    cutoff = Time.current - older_than
    total = 0
    loop do
      n = where('created_at < ?', cutoff).order(:id).limit(batch).delete_all
      total += n
      break if n < batch
    end
    total
  end

  # What the Graders page shows: nil when there is no row in the last 7 days.
  # One grouped query per breakdown and one bounded list; the evaluations JSON
  # is never loaded.
  Card = Data.define(:by_status, :by_verdict, :flagged)

  def self.card(now: Time.current)
    recent = where('created_at >= ?', now - CARD_DAYS.days)
    by_status = recent.group(:status).count
    return nil if by_status.empty?
    by_verdict = recent.where.not(diff_verdict: nil).group(:diff_verdict).count
    flagged = recent.where(diff_verdict: %w[mismatch structural]).order(id: :desc).limit(CARD_LIST_LIMIT)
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

      verdict = compare(sub)
      update!(diff_verdict: verdict)
      verdict.to_sym
    end
  end

  private

  # 'same', 'benign', 'timing', 'mismatch' or 'structural'
  def compare(sub)
    live = live_kind(sub)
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

  def live_kind(sub)
    case sub.status
    when 'compilation_error' then :compile_error
    when 'grader_error' then :grading_error
    else :graded
    end
  end
end
