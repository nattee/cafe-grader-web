# This is for calculating the score of a submission after testcases are evaluated
class Scorer
  include IsolateRunner
  include JudgeBase
  include Rails.application.routes.url_helpers

  # In MySQL's order (the column collation decides how code names compare);
  # ScoreMath takes its rows in this order and never sorts.
  def sorted_evaluation
    @sub.evaluations.joins(:testcase).includes(:testcase)
          .order(:group, :code_name, 'testcases.id ASC')
  end

  # The evaluations of the submission as ScoreMath rows (plain values), in
  # sorted_evaluation's order. Only evaluations of an existing testcase, as the
  # joins always did.
  def score_rows
    sorted_evaluation.map do |ev|
      tc = ev.testcase
      { testcase_id: tc.id, group: tc.group, code_name: tc.code_name, weight: tc.weight, score: ev.score, result: ev.result }
    end
  end

  # The three score-aggregation strategies (sum, group_min, raw_sum) and the
  # grading text are in ScoreMath, shared with the judge pool; they are
  # dispatched on Dataset#score_type. Semantics documented in
  # doc/dataset-scoring-and-evaluation.md — keep that file in sync when
  # modifying them.

  # main run function
  # calculate the score, assuming all required evaluation is completed
  # chain_id: the score job's chain, checked before the submission is written
  # (see JudgeBase#superseded?) — a rejudge onto another dataset would
  # otherwise fail the new grading with "Evaluations are missing"
  def process(sub, dataset, chain_id: nil)
    @sub = sub
    @working_dataset = dataset
    return superseded_result if superseded?(chain_id)

    # validate if sub has evaluations of all testcases of the dataset
    sub_tc_ids = @sub.evaluations.where.not(result: :waiting).pluck(:testcase_id).sort
    ds_tc_ids = @working_dataset.testcases.ids.sort
    if sub_tc_ids != ds_tc_ids
      msg = "Evaluations are missing, please rejudge."
      @sub.set_grading_error(msg)
      return EngineResponse::Result.failure(error: msg)
    end

    # calculate score
    rows = score_rows
    begin
      point = ScoreMath.points(@working_dataset.score_type, rows)
      grading_text = ScoreMath.grading_text(rows)
    rescue ScoreMath::ZeroWeight
      raise GraderError.new("All testcase weights are zero for Sub ##{@sub.id}", submission_id: @sub.id)
      # ScoreMath::NoGroup is not rescued: as the NoMethodError it replaces, it
      # reaches the grader's generic rescue (three tries, then the generic
      # grading error).
    end

    # calculate time
    max_time = @sub.evaluations.pluck(:time).map { |x| x || 0 }.max
    max_mem = @sub.evaluations.pluck(:memory).map { |x| x || 0 }.max

    # update result
    @sub.set_grading_complete(normalize_point_for_storage(point), grading_text, max_time, max_mem)

    judge_log "#{rb_sub(@sub)} completed with points = " + Rainbow("#{point} (#{grading_text})").color(COLOR_SCORE_RESULT)
    return EngineResponse::Result.success
  end

  # return appropriate evaluator class for the submission
  def self.get_scorer(submission)
    # todo: should return appropriate scorer class
    return self
  end

  private

  def normalize_point_for_storage(point)
    col = Submission.columns_hash['points']
    ScoreMath.normalize_point_for_storage(point, ScoreMath.max_points(precision: col&.precision, scale: col&.scale))
  end
end
