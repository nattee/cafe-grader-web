# The timeline of a job: what happened to it and when (spec 7.7, 7.8). Written
# by the pool endpoints (inside their locked transactions, through #append!)
# and by the legacy claim and report (through #append, which never raises).
#
# `event_type` is the column for the wire field `type` (`type` is ActiveRecord's
# inheritance column). Events the server writes itself have a NULL `seq`.
class JudgeJobEvent < ApplicationRecord
  # True once the table exists. A legacy judge host may run this code before
  # its web host has migrated. Memoised per process; a failed lookup is not
  # memoised (a transient error must not switch the timeline off for good).
  def self.table_present?
    return @table_present if defined?(@table_present)
    @table_present = connection.data_source_exists?(table_name)
  rescue StandardError => e
    Rails.logger.warn("[JudgeJobEvent] table lookup failed: #{e.class}")
    false
  end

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
    return nil unless table_present?
    append!(job, type: type, payload: payload, worker: worker, seq: seq, at: at)
  rescue ActiveRecord::RecordNotUnique
    nil
  rescue StandardError => e
    Rails.logger.warn("[JudgeJobEvent] could not write #{type} for job #{job&.id}: #{e.class}: #{e.message.to_s.truncate(200)}")
    nil
  end

  # Delete the events of the jobs of `scope`, then the jobs, in batches of ids.
  # Returns the number of jobs deleted. Events go first, so a job is never
  # left without its history while it is still listed; a job that disappears
  # between the two statements only leaves nothing behind.
  def self.delete_jobs_with_events(scope, batch: 5_000)
    total = 0
    scope.in_batches(of: batch) do |rel|
      ids = rel.pluck(:id)
      where(job_id: ids).delete_all if table_present?
      total += Job.where(id: ids).delete_all
    end
    total
  end
end
