module JudgePool
  # What happens to a job and its submission when an attempt does not end in a
  # grade (spec 7.8 T9-T12, T17). Every method runs on a job row the CALLER has
  # locked, inside the caller's transaction (Job.transaction + Job.lock), after
  # the lease check; none of them opens a transaction or takes a lock.
  module Attempt
    RESULT_LIMIT = 255

    # Clear the attempt: the submission's evaluations are deleted and it goes
    # back to `submitted`, so the next attempt starts clean and complete(done)
    # counts only its own results. A shadow job never touched the submission
    # (Task 13 clears its shadow row).
    def self.clear!(job)
      return if job.shadow?
      sub = Submission.find_by(id: job.arg)
      return unless sub
      Evaluation.where(submission_id: sub.id).delete_all
      sub.update_columns(status: Submission.statuses[:submitted], points: nil, grader_comment: nil, graded_at: nil,
                         compiler_message: nil, updated_at: Time.current)
    end

    # Back to `wait`. spend: true uses up the attempt (at the third: fail!),
    # false gives it back. exclude: a worker id the job keeps away from for
    # EXCLUSION_SECONDS (Claim reads the row's updated_at). The worker id stays
    # on the row for the timeline.
    def self.requeue!(job, spend:, exclude: nil, result: nil, message_for_user: nil)
      clear!(job)
      if spend && job.attempts >= MAX_ATTEMPTS
        return fail!(job, result: result || "gave up after #{job.attempts} attempts", message_for_user: message_for_user)
      end
      excluded = Array(job.excluded_worker_ids)
      excluded = (excluded + [exclude]).uniq if exclude
      job.update!(status: :wait, attempts: spend ? job.attempts : [job.attempts - 1, 0].max,
                  excluded_worker_ids: excluded, lease_token: nil, lease_expires_at: nil, deadline_at: nil)
      :wait
    end

    # The job ends in `error`; a non-shadow submission shows a grading error.
    def self.fail!(job, result:, message_for_user: nil)
      job.update!(status: :error, result: result.to_s[0, RESULT_LIMIT], lease_expires_at: nil, deadline_at: nil)
      unless job.shadow?
        sub = Submission.find_by(id: job.arg)
        if sub && !sub.set_grading_error(message_for_user.presence || GRADING_ERROR_FOR_USER)
          raise "submission #{sub.id} could not be saved"
        end
      end
      :error
    end
  end
end
