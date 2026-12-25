module JudgePool
  # What a failure report does (spec 6.7 and 7.8 T9-T11), by the fault domain
  # of its class (CafeJudge::Failure.domain).
  #
  # Two halves, because of the lock order (worker row first, then job row;
  # never job then worker):
  #   .apply!   runs INSIDE the caller's transaction, on a job row the caller
  #             has locked after the lease check. It writes only the job, the
  #             submission and the timeline.
  #   .settle!  runs AFTER that transaction has committed. It writes the worker
  #             row (last_failure) and the dataset row (quarantine), neither of
  #             which may be written while the job row is held.
  # If the process dies between the two commits the job is already back in the
  # queue and only the diagnostic note or the quarantine is missing: the next
  # report of the same fault writes it again.
  module Faults
    LIMITS = { 'message' => 2_000, 'message_for_user' => 250, 'exception' => 1_000, 'job_dir' => 255 }.freeze
    LOG_TAIL_BYTES = 8_192
    QUARANTINE_REASON_LIMIT = 255
    FILE_GONE_RESULT = 'file gone; snapshot renewed'.freeze

    # A failure report from the wire, cut to bounds. A field of the wrong
    # type is dropped. Raises Invalid for an unknown class or phase.
    def self.clean(raw)
      raise Invalid.new('failure must be an object', ['failure']) unless raw.is_a?(Hash)
      f = raw.with_indifferent_access
      problems = []
      problems << "failure.class must be one of #{CafeJudge::Failure::CLASSES.join(', ')}" unless CafeJudge::Failure::CLASSES.include?(f['class'])
      problems << "failure.phase must be one of #{CafeJudge::Failure::PHASES.join(', ')}" unless CafeJudge::Failure::PHASES.include?(f['phase'])
      raise Invalid.new('invalid failure report', problems) if problems.any?

      out = { 'class' => f['class'], 'phase' => f['phase'] }
      out['testcase_id'] = f['testcase_id'] if f['testcase_id'].is_a?(Integer) && f['testcase_id'].between?(0, 2_147_483_647)
      LIMITS.each { |k, n| out[k] = f[k][0, n] if f[k].is_a?(String) }
      if f['agent_log_tail'].is_a?(String)
        out['agent_log_tail'] = f['agent_log_tail'].byteslice(0, LOG_TAIL_BYTES).scrub('')
      end
      if f['isolate_meta'].is_a?(Hash)
        meta = f['isolate_meta']
        out['isolate_meta'] = { 'status' => meta['status'].to_s[0, 64], 'message' => meta['message'].to_s[0, 255] }
      end
      out
    end

    # `failure` is a clean report. Appends the `failed` event, applies the
    # transition, returns it: :T9, :T10, :T10a, :T11 (quarantine),
    # :T11_resnapshot (a first file_gone), :server (fetch_failed, ruling 11).
    def self.apply!(job, worker, failure)
      JudgeJobEvent.append!(job, type: 'failed', worker: worker, payload: failure)
      klass = failure['class']
      case CafeJudge::Failure.domain(klass)
      when :job
        Attempt.requeue!(job, spend: true, exclude: worker.id, result: "#{klass}: #{failure['message']}",
                              message_for_user: failure['message_for_user'])
        :T9
      when :worker
        Attempt.requeue!(job, spend: false)
        :T10
      when :capability
        Attempt.requeue!(job, spend: false)
        :T10a
      when :dataset
        if klass == 'file_gone' && job.resnapshot_of_id.nil?
          resnapshot!(job)
        else
          Attempt.requeue!(job, spend: false)
          :T11
        end
      else
        Attempt.requeue!(job, spend: false)
        :server
      end
    end

    # A first file_gone: the snapshot names a file the server no longer holds.
    # This job ends; a new generation is built from the files held now. A
    # shadow job has no generation of its own to renew (Task 13).
    def self.resnapshot!(job)
      job.update!(status: :error, result: FILE_GONE_RESULT, lease_expires_at: nil, deadline_at: nil)
      unless job.shadow?
        sub = Submission.find(job.arg)
        dataset = Dataset.find_by(id: job.dataset_id) || sub.problem.live_dataset
        sub.add_judge_job(dataset, job.priority, resnapshot_of: job)
      end
      :T11_resnapshot
    end

    # After the commit: the worker's last_failure (T10, T10a) and the dataset's
    # quarantine (T11). Neither takes a lock the job transaction could wait on.
    def self.settle!(transition, worker:, dataset_id:, failure:, job_id:)
      case transition
      when :T10, :T10a
        note = failure.except('agent_log_tail').merge('job_id' => job_id, 'at' => Time.current.iso8601)
        JudgeWorker.where(id: worker.id).first&.update_columns(last_failure: note)
      when :T11
        quarantine!(dataset_id, worker, failure)
      end
    end

    # One guarded statement (only a dataset not yet quarantined changes, so the
    # first reason stays) and, when it changed a row, one audit row. No
    # `update!`: that runs the dataset's validations and callbacks.
    def self.quarantine!(dataset_id, worker, failure)
      reason = "#{failure['class']}: #{failure['message']}"[0, QUARANTINE_REASON_LIMIT]
      now = Time.current
      changed = Dataset.where(id: dataset_id, judge_quarantined_at: nil)
                       .update_all(judge_quarantined_at: now, judge_quarantine_reason: reason)
      return if changed.zero?
      AuditLog.record!(auditable: Dataset.find(dataset_id), action: 'judge_quarantine',
                       actor_note: "judge worker #{worker.name}",
                       object_changes: { 'judge_quarantined_at' => [nil, now.iso8601], 'judge_quarantine_reason' => [nil, reason] })
    end
  end
end
