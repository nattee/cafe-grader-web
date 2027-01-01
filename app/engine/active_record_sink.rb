# The legacy host's CafeJudge::ResultSink: writes what the library reports to
# the database, the same columns the engine classes wrote before the move.
# A failure becomes the GraderError the job chain has always handled
# (Grader#check_and_run_job), carrying the library error's message and flags.
class ActiveRecordSink
  include CafeJudge::ResultSink

  COMPILER_MESSAGE_LIMIT = 15_000
  TARGET_SCORE_ABS_LIMIT = 1_000_000_000.to_d
  # Fallback when score column metadata is unavailable.
  FALLBACK_STORED_SCORE_MAX = 99.999999.to_d

  # dataset: the dataset a testcase result belongs to (its evaluation type
  # sets the bounds of a stored score); testcases: the Testcase records the
  # results are for. Neither is needed for compile results.
  def initialize(submission, dataset: nil, testcases: [])
    @sub = submission
    @dataset = dataset
    @testcases = testcases.index_by(&:id)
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

  # One row per (submission, testcase), held by a unique index: find first,
  # and if two writers race to create it, the loser finds the winner's row.
  # Only the fields the result carries are written (an isolate XX leaves
  # time, memory, score and result_text as they were). The row is made with
  # the Testcase record the job loaded, as before the move: its belongs_to
  # check then passes even when the testcase was deleted during the job.
  def testcase(result)
    fields = result.fields
    fields = fields.merge(score: normalize_score_for_storage(fields[:score])) if fields.key?(:score)
    key = @testcases.key?(result.testcase_id) ? { testcase: @testcases[result.testcase_id] } : { testcase_id: result.testcase_id }
    e = Evaluation.find_by(submission: @sub, **key) ||
        Evaluation.create_or_find_by!(submission: @sub, **key)
    e.update(fields)
  end

  def failed(error)
    raise GraderError.new(error.message,
                          submission_id: @sub.id,
                          message_for_user: error.message_for_user,
                          end_job: error.end_job,
                          update_submission: error.update_submission)
  end

  # ONE normalisation of a testcase score, shared by the live write above and
  # by the shadow writer: clamp to the dataset's bounds, then round to the
  # column's scale (what the decimal column would hold), so a shadow score is
  # exactly what the live row holds. nil stays nil.
  def self.normalize_score(score, dataset)
    return nil if score.nil?

    numeric_score = score.to_d
    min_score, max_score = score_bounds_for_dataset(dataset)
    numeric_score = max_score if numeric_score > max_score
    numeric_score = min_score if numeric_score < min_score
    scale = Evaluation.columns_hash['score']&.scale
    scale ? numeric_score.round(scale) : numeric_score
  end

  def self.score_bounds_for_dataset(dataset)
    # Keep all non-raw modes compatible with historical scoring semantics.
    return [0.to_d, 1.to_d] unless dataset&.custom_testlib_raw?

    raw_max_score = [max_score_supported_by_column, TARGET_SCORE_ABS_LIMIT].min
    [-raw_max_score, raw_max_score]
  end

  def self.max_score_supported_by_column
    col = Evaluation.columns_hash['score']
    precision = col&.precision
    scale = col&.scale || 0

    if precision.present? && precision > scale
      digits_before_decimal = precision - scale
      (10.to_d**digits_before_decimal) - (1.to_d / (10.to_d**scale))
    else
      FALLBACK_STORED_SCORE_MAX
    end
  end

  private

  def normalize_score_for_storage(score)
    self.class.normalize_score(score, @dataset)
  end
end
