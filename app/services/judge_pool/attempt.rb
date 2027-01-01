module JudgePool
  # What happens to a job and its submission when an attempt does not end in a
  # grade (spec 7.8 T9-T12, T17). Every method runs on a job row the CALLER has
  # locked, inside the caller's transaction (Job.transaction + Job.lock), after
  # the lease check; none of them opens a transaction or takes a lock.
  module Attempt
    RESULT_LIMIT = 255

    # Clear the attempt: the submission's evaluations are deleted and it goes
    # back to `submitted`, so the next attempt starts clean and complete(done)
    # counts only its own results. A shadow job never touched the submission:
    # its own shadow row is cleared instead.
    def self.clear!(job)
      if job.shadow?
        ShadowGrading.lock.find_by(job_id: job.id)&.then do |row|
          row.update!(evaluations: {}, compile_ok: nil, points: nil, grader_comment: nil) if row.pending?
        end
        return
      end
      sub = Submission.find_by(id: job.arg)
      return unless sub
      # by primary key: a DELETE by submission_id would hold a gap lock on the
      # evaluations index until the caller's commit (see Submission#add_judge_job)
      eval_ids = Evaluation.where(submission_id: sub.id).pluck(:id)
      Evaluation.where(id: eval_ids).delete_all if eval_ids.any?
      sub.update_columns(status: Submission.statuses[:submitted], points: nil, grader_comment: nil, graded_at: nil,
                         compiler_message: nil, updated_at: Time.current)
    end

    # Back to `wait`. `attempts` is the number of claims and only a claim
    # changes it (it numbers the timeline events, so it never goes down).
    # spend: true uses up one of the attempts that count against MAX_ATTEMPTS
    # (`spent_attempts`; the one that would be the last: fail!), false gives the
    # attempt back, which leaves both counters alone -- except on a job already
    # claimed MAX_CLAIMS times, where it spends one all the same. exclude: a
    # worker id the job keeps away from for EXCLUSION_SECONDS (Claim reads the
    # row's updated_at). The worker id stays on the row for the timeline.
    # Returns :wait or :error.
    def self.requeue!(job, spend:, exclude: nil, result: nil, message_for_user: nil)
      clear!(job)
      claims_spent = !spend && job.attempts >= MAX_CLAIMS
      spend ||= claims_spent
      spent = job.spent_attempts + (spend ? 1 : 0)
      if spend && spent >= MAX_ATTEMPTS
        job.update_columns(spent_attempts: spent)
        result ||= claims_spent ? "gave up: claimed #{job.attempts} times, #{spent} tries used" : "gave up after #{spent} attempts"
        return fail!(job, result: result, message_for_user: message_for_user)
      end
      excluded = Array(job.excluded_worker_ids)
      excluded = (excluded + [exclude]).uniq if exclude
      job.update!(status: :wait, spent_attempts: spent,
                  excluded_worker_ids: excluded, lease_token: nil, lease_expires_at: nil, deadline_at: nil)
      :wait
    end

    # The job ends in `error`; a non-shadow submission shows a grading error.
    # A submission that cannot be saved is logged and noted on the job's result:
    # the job is over either way.
    def self.fail!(job, result:, message_for_user: nil)
      job.update!(status: :error, result: result.to_s[0, RESULT_LIMIT], lease_expires_at: nil, deadline_at: nil)
      if job.shadow?
        ShadowGrading.fail_for_job!(job, last_failure(job, result))
      else
        sub = Submission.find_by(id: job.arg)
        if sub && !sub.set_grading_error(message_for_user.presence || GRADING_ERROR_FOR_USER)
          Rails.logger.warn("[JudgePool::Attempt] job #{job.id}: submission #{sub.id} could not be saved: #{sub.errors.full_messages.to_sentence.truncate(200)}")
          note = ' (submission could not be saved)'
          job.update_columns(result: job.result.to_s[0, RESULT_LIMIT - note.length] + note)
        end
      end
      :error
    end

    # The report of the attempt that ended the job (its `failed` event), else
    # the job's result line (a lease or a ceiling that ran out has no report).
    def self.last_failure(job, result)
      payload = JudgeJobEvent.where(job_id: job.id, attempt: job.attempts, event_type: 'failed').order(:id).last&.payload if JudgeJobEvent.table_present?
      payload.is_a?(Hash) ? payload : { 'result' => result.to_s[0, RESULT_LIMIT] }
    end
    private_class_method :last_failure
  end
end
