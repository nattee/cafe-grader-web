module JudgePool
  # Version of the judge API (/judge/v1) a worker and the server must share.
  PROTOCOL = 1

  # Spec 6.4 and 7.8: how long a worker's hold on a job lasts without a renewal,
  # how many attempts a job gets, and how long a worker that failed a job is
  # kept off it (so a pool of one worker still retries).
  LEASE_SECONDS = 120
  MAX_ATTEMPTS = 3
  EXCLUSION_SECONDS = 60

  # What a student sees when a job ends in a grading error with no better
  # message (the legacy path's sentence, Grader#check_and_run_job).
  GRADING_ERROR_FOR_USER = 'Internal grading error after 3 retries, please rejudge.'.freeze

  # The submission cannot be described to a judge worker (a testcase with no
  # attached file, an unusable file name, ...). It is graded on the legacy path.
  class NotPoolable < StandardError; end

  # A request body the server refuses (422). `details` lists what is wrong.
  class Invalid < StandardError
    attr_reader :details

    def initialize(message = 'invalid request', details = [])
      super(message)
      @details = Array(details)
    end
  end

  # What applies a leased job's results to the database. Task 13 adds the
  # shadow writer; until then a shadow job's results are dropped (it must
  # never touch the live submission).
  def self.writer_for(job)
    job.shadow? ? NullWriter.new : LiveWriter.new(job)
  end

  class NullWriter
    def compiled(ok:, compiler_message:); end
    def testcase(testcase_id:, fields:); end
  end
end
