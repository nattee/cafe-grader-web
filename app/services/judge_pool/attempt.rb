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

    # Back to `wait`. `attempts` is the number of claims and only a claim
    # changes it (it numbers the timeline events, so it never goes down).
    # spend: true uses up one of the attempts that count against MAX_ATTEMPTS
    # (`spent_attempts`; the one that would be the last: fail!), false gives the
    # attempt back, which leaves both counters alone. exclude: a worker id the
    # job keeps away from for EXCLUSION_SECONDS (Claim reads the row's
    # updated_at). The worker id stays on the row for the timeline.
    def self.requeue!(job, spend:, exclude: nil, result: nil, message_for_user: nil)
      clear!(job)
      spent = job.spent_attempts + (spend ? 1 : 0)
      if spend && spent >= MAX_ATTEMPTS
        job.update_columns(spent_attempts: spent)
        return fail!(job, result: result || "gave up after #{spent} attempts", message_for_user: message_for_user)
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
      unless job.shadow?
        sub = Submission.find_by(id: job.arg)
        if sub && !sub.set_grading_error(message_for_user.presence || GRADING_ERROR_FOR_USER)
          Rails.logger.warn("[JudgePool::Attempt] job #{job.id}: submission #{sub.id} could not be saved: #{sub.errors.full_messages.to_sentence.truncate(200)}")
          note = ' (submission could not be saved)'
          job.update_columns(result: job.result.to_s[0, RESULT_LIMIT - note.length] + note)
        end
      end
      :error
    end
  end
end
