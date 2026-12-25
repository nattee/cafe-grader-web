module JudgePool
  # POST /judge/v1/jobs/:id/complete (spec 6.6, 7.4, 7.8 T5-T11).
  #
  # ONE transaction with the JOB row locked (blocking FOR UPDATE). The lease is
  # checked under the lock and every guard is re-checked there; a refused
  # request writes nothing (a 409 or 422 is decided before the first write).
  # The score is computed here from the job's snapshot: the worker never sends
  # points.
  #
  # LOCK ORDER: the worker row is never locked or written inside the
  # transaction (that would be job, then worker). The worker's last_failure and
  # the dataset's quarantine are written by Faults.settle! after the commit.
  class Complete
    Result = Data.define(:status, :body)

    OUTCOMES = %w[done compilation_error infrastructure_error].freeze
    MAX_MISSING_LISTED = 100
    CHANGED_RESULT = 'dataset changed during grading'.freeze

    def initialize(job_id, worker:, token:, body:)
      @job_id = job_id
      @worker = worker
      @token = token
      @body = (body || {}).to_h.with_indifferent_access
    end

    # A Result(status:, body:); raises Invalid (422 with details).
    def call
      outcome = @body['outcome']
      raise Invalid.new("outcome must be one of #{OUTCOMES.join(', ')}", ['outcome']) unless OUTCOMES.include?(outcome)
      failure = outcome == 'infrastructure_error' ? Faults.clean(@body['failure']) : nil
      @settle = nil
      @shadow_row_id = nil

      result = Job.transaction do
        job = Job.lock.find_by(id: @job_id, job_type: :grade)
        next lost(@job_id, :no_job) unless job
        next ok if repeat?(job, outcome)
        reason = Lease.check(job, worker: @worker, token: @token)
        next lost(job.id, reason) if reason

        case outcome
        when 'done' then done(job)
        when 'compilation_error' then compilation_error(job)
        else infrastructure_error(job, failure)
        end
      end
      # after the commit, no lock held
      settle(failure)
      diff_shadow
      result
    end

    private

    # The job transaction has committed: whatever goes wrong here never changes
    # the answer (the job was decided; a retry would only be a 409).
    def settle(failure)
      return unless @settle
      Faults.settle!(@settle[:transition], worker: @worker, dataset_id: @settle[:dataset_id], failure: failure, job_id: @job_id, shadow: @settle[:shadow])
    rescue StandardError => e
      Rails.logger.warn("[JudgePool::Complete] job #{@job_id}: settle failed: #{e.class}: #{e.message.to_s.truncate(200)}")
    end

    # After the commit, no lock held: a shadow job that was graded is compared
    # with the live result when that is final. Rescued: it never changes the answer.
    def diff_shadow
      return unless @shadow_row_id
      ShadowGrading.find_by(id: @shadow_row_id)&.diff_if_ready!
    rescue StandardError => e
      Rails.logger.warn("[JudgePool::Complete] job #{@job_id}: shadow diff failed: #{e.class}: #{e.message.to_s.truncate(200)}")
    end

    def ok(extra = {}) = Result.new(200, { ok: true }.merge(extra))

    def lost(job_id, reason)
      Rails.logger.warn("[JudgePool::Complete] job #{job_id} worker #{@worker&.id}: lease refused (#{reason})")
      Result.new(409, { error: 'lost' })
    end

    # Rule 3 of spec 6.2: the attempt that completed the job sending the same
    # outcome again is a 200 that changes nothing.
    def repeat?(job, outcome)
      return false unless job.success? && job.lease_token.present? && @token.is_a?(String) && job.judge_worker_id == @worker&.id
      return false unless ActiveSupport::SecurityUtils.secure_compare(job.lease_token, @token)
      stored = JudgeJobEvent.where(job_id: job.id, event_type: 'completed').order(:id).last
      stored.present? && stored.payload['outcome'] == outcome
    end

    def completed_event(job, outcome)
      JudgeJobEvent.append!(job, type: 'completed', worker: @worker,
                                 payload: { outcome: outcome, max_runtime_ms: int(@body['max_runtime_ms']),
                                            peak_memory_kb: int(@body['peak_memory_kb']) })
    end

    def int(v) = v.is_a?(Integer) && v.between?(0, 2_147_483_647) ? v : nil

    def snapshot_ids(job) = Array(job.envelope.dig('dataset', 'testcases')).map { |t| t['id'] }

    def done(job)
      snap = snapshot_ids(job)
      # T7 first (ruling 5): a testcase deleted mid-job leaves a result the
      # server cannot store, which would otherwise be a 422 three times.
      return dataset_changed(job) if Testcase.where(dataset_id: job.dataset_id).pluck(:id).sort != snap.sort

      return shadow_done(job, snap) if job.shadow?

      evals = Evaluation.where(submission_id: job.arg, testcase_id: snap).where.not(result: :waiting).to_a
      missing = snap - evals.map(&:testcase_id)
      if missing.any?
        return Result.new(422, { error: 'results missing', missing: missing.first(MAX_MISSING_LISTED) })
      end

      sub = Submission.find(job.arg)
      results = evals.map { |e| { testcase_id: e.testcase_id, result: e.result, score: e.score, time: e.time, memory: e.memory } }
      begin
        s = SnapshotScorer.new(job.envelope, results).call
      rescue ScoreMath::ZeroWeight
        return scorer_error(job, sub, "All testcase weights are zero for Sub ##{sub.id}") # T6b: the scorer's message of today
      rescue ScoreMath::NoGroup => e
        return scorer_error(job, sub, "#{e.message} (Sub ##{sub.id})")
      end
      return unsaved(job, sub) unless sub.set_grading_complete(s[:points], s[:grading_text], s[:max_time], s[:max_mem])
      finish(job, 'done')
    end

    # T6 for a shadow: the same checks and the same scorer, on the shadow row's
    # results. The submission and its evaluations are not read or written. The
    # shadow row is locked after the job row (the order everywhere).
    def shadow_done(job, snap)
      row = ShadowGrading.lock.find_by(job_id: job.id)
      return finish(job, 'done') unless row && row.pending? # nothing to store a result in

      stored = row.evaluations || {}
      missing = snap.reject { |id| stored.dig(id.to_s, 'result').present? && stored.dig(id.to_s, 'result') != 'waiting' }
      if missing.any?
        return Result.new(422, { error: 'results missing', missing: missing.first(MAX_MISSING_LISTED) })
      end

      results = snap.map do |id|
        e = stored[id.to_s]
        { testcase_id: id, result: e['result'], score: e['score']&.to_d, time: e['time'], memory: e['memory'] }
      end
      begin
        s = SnapshotScorer.new(job.envelope, results).call
      rescue ScoreMath::ZeroWeight, ScoreMath::NoGroup => e
        return shadow_scorer_error(job, row, e.message)
      end
      row.update!(points: s[:points], grader_comment: s[:grading_text], status: 'graded')
      @shadow_row_id = row.id
      finish(job, 'done')
    end

    # The shadow row fails with the scorer's message; the job ends like a live
    # one that could not be scored, answered 200.
    def shadow_scorer_error(job, row, message)
      row.update!(status: 'failed', failure: { 'class' => 'scorer', 'message' => message.to_s[0, 250] })
      job.update!(status: :error, result: message.to_s.truncate(Attempt::RESULT_LIMIT), lease_expires_at: nil, deadline_at: nil)
      completed_event(job, 'done')
      ok
    end

    # T6b: the job ends with the scorer's message, which the student sees.
    def scorer_error(job, sub, message)
      job.update!(status: :error, result: message.truncate(Attempt::RESULT_LIMIT), lease_expires_at: nil, deadline_at: nil)
      return unsaved(job, sub) unless sub.set_grading_error(message)
      completed_event(job, 'done')
      ok
    end

    # The final write of the submission was refused (a validation): the job is
    # over, a retry could not succeed, so it ends as an error and the answer is
    # 200. The rows written by this request before it are rolled back by the
    # caller's transaction only on an exception, so none is left half-done: this
    # is the first write of the submission.
    def unsaved(job, sub)
      note = "submission could not be saved: #{sub.errors.full_messages.to_sentence.truncate(200)}"
      Rails.logger.warn("[JudgePool::Complete] job #{job.id}: #{note}")
      job.update!(status: :error, result: note.truncate(Attempt::RESULT_LIMIT), lease_expires_at: nil, deadline_at: nil)
      JudgeJobEvent.append!(job, type: 'completed', worker: @worker,
                                 payload: { outcome: @body['outcome'], max_runtime_ms: int(@body['max_runtime_ms']),
                                            peak_memory_kb: int(@body['peak_memory_kb']), result: job.result })
      ok
    end

    # T7. The old generation ends; a new one starts from the dataset as it is
    # now. A shadow job just ends (the live generation is not ours to restart).
    def dataset_changed(job)
      job.update!(status: :error, result: CHANGED_RESULT, lease_expires_at: nil, deadline_at: nil)
      completed_event(job, 'done')
      if job.shadow?
        ShadowGrading.fail_for_job!(job, { 'class' => 'dataset_changed', 'result' => CHANGED_RESULT })
      else
        sub = Submission.find(job.arg)
        dataset = Dataset.find_by(id: job.dataset_id) || sub.problem.live_dataset
        sub.add_judge_job(dataset, job.priority)
      end
      ok(regraded: !job.shadow?)
    end

    # T8
    def compilation_error(job)
      return shadow_compilation_error(job) if job.shadow?
      if Submission.where(id: job.arg).pick(:status) != 'compilation_error'
        return Result.new(422, { error: 'the compile result of this job was not a compilation error', details: ['outcome'] })
      end
      finish(job, 'compilation_error')
    end

    # T8 for a shadow: the shadow row must hold a failed compile; it is then graded
    # (0 points, 'Compilation error', as the compile report stored it).
    def shadow_compilation_error(job)
      row = ShadowGrading.lock.find_by(job_id: job.id)
      return finish(job, 'compilation_error') unless row && row.pending? # nothing to store a result in
      unless row.compile_ok == false
        return Result.new(422, { error: 'the compile result of this job was not a compilation error', details: ['outcome'] })
      end
      row.update!(status: 'graded')
      @shadow_row_id = row.id
      finish(job, 'compilation_error')
    end

    def finish(job, outcome)
      job.update!(status: :success, deadline_at: nil)
      completed_event(job, outcome)
      ok
    end

    # T9, T10, T10a, T11 (and fetch_failed): the failure report.
    def infrastructure_error(job, failure)
      completed_event(job, 'infrastructure_error') # before the failure is applied: both events carry this attempt
      transition = Faults.apply!(job, @worker, failure)
      @settle = { transition: transition, dataset_id: job.dataset_id, shadow: job.shadow? }
      ok(transition: transition.to_s)
    end
  end
end
