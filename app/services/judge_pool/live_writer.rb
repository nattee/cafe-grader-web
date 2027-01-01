module JudgePool
  # Writes what a worker reports about a job to the submission, through the
  # same sink the legacy path uses, so the columns, the cuts and the score
  # bounds are the legacy ones. The caller holds the job row locked.
  class LiveWriter
    def initialize(job)
      @job = job
    end

    def compiled(ok:, compiler_message:)
      sink.compiled(CafeJudge::CompileResult.new(ok: ok, message: compiler_message.to_s))
    end

    # Returns without writing when the testcase row no longer exists (it was
    # deleted while the job ran; complete answers that with a new generation).
    def testcase(testcase_id:, fields:)
      tc = Testcase.find_by(id: testcase_id)
      return unless tc
      ActiveRecordSink.new(submission, dataset: dataset, testcases: [tc])
                      .testcase(CafeJudge::TestcaseResult.new(testcase_id: testcase_id, fields: fields))
    end

    private

    def submission
      @submission ||= Submission.find(@job.arg)
    end

    def dataset
      @dataset ||= Dataset.find_by(id: @job.dataset_id)
    end

    def sink
      @sink ||= ActiveRecordSink.new(submission, dataset: dataset)
    end
  end
end
