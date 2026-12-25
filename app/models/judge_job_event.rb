# The timeline of a job: what happened to it and when (spec 7.7, 7.8). Written
# by the pool endpoints (inside their locked transactions, through #append!)
# and by the legacy claim and report (through #append, which never raises).
#
# `event_type` is the column for the wire field `type` (`type` is ActiveRecord's
# inheritance column). Events the server writes itself have a NULL `seq`.
class JudgeJobEvent < ApplicationRecord
  # table_present? (the rule of OptionalTable); the legacy callers below ask
  # Job.pool_schema? first.
  include OptionalTable

  # Raising form, for the pool endpoints: a failure rolls their transaction
  # back. Callers check table_present? (the pool schema has the table).
  # A duplicate (job, attempt, seq) raises ActiveRecord::RecordNotUnique.
  def self.append!(job, type:, payload: {}, worker: nil, seq: nil, at: Time.current, attempt: nil)
    attempt ||= job.has_attribute?(:attempts) ? job.attempts.to_i : 0
    create!(job_id: job.id, attempt: attempt, judge_worker_id: worker&.id, seq: seq,
            event_type: type.to_s, at: at, payload: payload)
  end

  # Never raises: any error is logged and nil returned; nothing happens when
  # the table does not exist. A duplicate (job, attempt, seq) returns nil.
  def self.append(job, type:, payload: {}, worker: nil, seq: nil, at: Time.current)
    return nil unless Job.pool_schema? && table_present?
    append!(job, type: type, payload: payload, worker: worker, seq: seq, at: at)
  rescue ActiveRecord::RecordNotUnique
    nil
  rescue StandardError => e
    Rails.logger.warn("[JudgeJobEvent] could not write #{type} for job #{job&.id}: #{e.class}: #{e.message.to_s.truncate(200)}")
    nil
  end

  # Delete the jobs of `scope` and their events, in batches of ids. Returns
  # the number of jobs deleted. The DELETE of the jobs applies the scope's
  # conditions again, so a job that left the scope after its id was read (a
  # Retry put it back in the queue) stays, and so do its events: only the
  # events of the jobs that are gone are deleted. If the process stops between
  # the two statements, the events left behind go with the orphan sweep.
  def self.delete_jobs_with_events(scope, batch: 5_000)
    events = Job.pool_schema? && table_present?
    total = 0
    last_id = 0
    loop do
      ids = scope.where('jobs.id > ?', last_id).reorder(:id).limit(batch).pluck(:id)
      break if ids.empty?
      last_id = ids.last
      deleted = scope.where(id: ids).delete_all
      total += deleted
      if events && deleted > 0
        gone = deleted == ids.size ? ids : ids - Job.where(id: ids).pluck(:id)
        where(job_id: gone).delete_all
      end
      break if ids.size < batch
    end
    total
  end

  ORPHAN_AFTER = 2.days
  ORPHAN_SCAN_BATCHES = 200

  # The events of jobs that are gone (deleted outside delete_jobs_with_events:
  # replay tooling of an older revision, a host still on old code during a
  # deploy, a process stopped mid-way) and older than ORPHAN_AFTER. Walks the
  # table in id order, `batch` rows at a time, and stops at the first batch
  # with no event that old (events are written in time order) or after
  # ORPHAN_SCAN_BATCHES batches. Returns the number deleted.
  def self.delete_orphans(now: Time.current, batch: 5_000)
    return 0 unless Job.pool_schema? && table_present?
    cutoff = now - ORPHAN_AFTER
    cursor = 0
    total = 0
    ORPHAN_SCAN_BATCHES.times do
      rows = where('judge_job_events.id > ?', cursor).order(:id).limit(batch).pluck(:id, :job_id, :at)
      break if rows.empty?
      cursor = rows.last[0]
      old = rows.select { |_, _, at| at < cutoff }
      break if old.empty?
      live = Job.where(id: old.map { |_, job_id, _| job_id }.uniq).pluck(:id).to_set
      orphans = old.reject { |_, job_id, _| live.include?(job_id) }.map(&:first)
      total += where(id: orphans).delete_all if orphans.any?
      break if rows.size < batch
    end
    total
  end
end
