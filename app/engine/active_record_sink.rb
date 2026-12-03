# The legacy host's CafeJudge::ResultSink: writes what the library reports to
# the database, the same columns the engine classes wrote before the move.
# A failure becomes the GraderError the job chain has always handled
# (Grader#check_and_run_job), carrying the library error's message and flags.
class ActiveRecordSink
  include CafeJudge::ResultSink

  COMPILER_MESSAGE_LIMIT = 15_000

  def initialize(submission)
    @sub = submission
  end

  def compiled(result)
    message = result.message.truncate(COMPILER_MESSAGE_LIMIT)
    if result.ok
      @sub.update(status: :compilation_success, compiler_message: message)
    else
      @sub.update(status: :compilation_error, compiler_message: message,
                  points: 0, grader_comment: 'Compilation error', graded_at: Time.zone.now)
    end
  end

  def failed(error)
    raise GraderError.new(error.message,
                          submission_id: @sub.id,
                          message_for_user: error.message_for_user,
                          end_job: error.end_job,
                          update_submission: error.update_submission)
  end
end
