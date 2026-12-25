module JudgePool
  # Stores what a worker reports about a SHADOW job in its `shadow_gradings` row.
  # It never touches the submission or its `evaluations` rows. The caller (the
  # progress transaction) holds the JOB row locked; the shadow row is locked
  # here, inside the same transaction (order: job row, then shadow row; never
  # the reverse). JSON columns take Ruby hashes. What is stored per testcase is
  # numbers and the result code only: no text a worker wrote.
  class ShadowWriter
    def initialize(job)
      @job = job
    end

    def compiled(ok:, compiler_message:)
      row = locked_row or return
      attrs = { compile_ok: ok ? true : false, judge_worker_id: @job.judge_worker_id }
      attrs.merge!(grader_comment: ShadowGrading::COMPILE_ERROR_COMMENT, points: 0) unless ok
      row.update!(attrs)
    end

    # Merges one entry into `evaluations`: read, merge in Ruby, write.
    def testcase(testcase_id:, fields:)
      row = locked_row or return
      entries = (row.evaluations || {}).dup
      entries[testcase_id.to_i.to_s] = entry(fields)
      row.update!(evaluations: entries, judge_worker_id: @job.judge_worker_id)
    end

    private

    def entry(fields)
      e = { 'result' => fields[:result].to_s }
      # the live write's own normalisation (clamp, then the column's scale), so the
      # stored score is what the live evaluation row would hold; a decimal string
      e['score'] = ActiveRecordSink.normalize_score(fields[:score], dataset).to_s('F') if fields[:score].is_a?(Numeric)
      e['time'] = fields[:time].to_i if fields[:time].is_a?(Integer)
      e['memory'] = fields[:memory].to_i if fields[:memory].is_a?(Integer)
      e
    end

    def dataset
      @dataset = Dataset.find_by(id: @job.dataset_id) unless defined?(@dataset)
      @dataset
    end

    # locked once per writer (one request, one transaction); nil when the row
    # is gone or no longer pending (the job is not ours to write for then)
    def locked_row
      @row = ShadowGrading.lock.find_by(job_id: @job.id) unless defined?(@row)
      @row&.pending? ? @row : nil
    end
  end
end
