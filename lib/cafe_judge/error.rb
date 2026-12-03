module CafeJudge
  # A grading failure with the flags the host needs to decide what to record:
  # whether the job ends in error, whether the submission is updated, and what
  # the student sees.
  class Error < StandardError
    attr_reader :message_for_user, :end_job, :update_submission, :failure_class

    def initialize(msg = 'Generic grader error',
                   message_for_user: msg,
                   end_job: true,
                   update_submission: true,
                   failure_class: nil)
      super(msg)
      @message_for_user = message_for_user
      @end_job = end_job
      @update_submission = update_submission
      @failure_class = failure_class
    end
  end
end
