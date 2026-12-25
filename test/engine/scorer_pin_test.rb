require 'test_helper'

# Pins the numbers the legacy Scorer produces today, for each score type, so
# the extraction of its arithmetic into ScoreMath (and the server-side scoring
# of the judge pool, which uses ScoreMath too) cannot change them. The
# expectations were taken from the Scorer before the extraction; do not edit
# them to make a refactor pass.
class ScorerPinTest < ActiveSupport::TestCase
  # [group, weight, code_name, result, score, time, memory]; the nil group
  # sorts first, unequal weights inside a group, a nil score, a nil time.
  ROWS = [
    [nil, 5,  'a',  :correct,      1,   10,  100],
    [1,   10, 'b1', :correct,      1,   20,  200],
    [1,   30, 'b2', :wrong,        nil, 300, 150],
    [2,   20, 'c1', :partial,      0.5, 40,  400],
    [2,   20, 'c2', :correct,      1,   50,  50],
    [3,   15, 'd1', :time_limit,   0,   1000, 10],
    [3,   15, 'd2', :grader_error, nil, nil, nil]
  ].freeze

  setup do
    @sub = submissions(:add1_by_admin)
    @sub.evaluations.delete_all
  end

  def build(score_type, rows = ROWS)
    ds = Dataset.create!(problem: @sub.problem, name: "pin_#{score_type}", score_type: score_type)
    rows.each_with_index do |(group, weight, code, result, score, time, mem), i|
      tc = ds.testcases.create!(problem: @sub.problem, num: i + 1, group: group, weight: weight, code_name: code, input: 'i', sol: 's')
      Evaluation.create!(submission: @sub, testcase: tc, result: result, score: score, time: time, memory: mem)
    end
    ds
  end

  def score(ds)
    @sub = Submission.find(@sub.id) # a fresh object: the evaluations were made behind its association
    Scorer.new('pin-worker', 97).process(@sub, ds)
    @sub.reload
  end

  test 'sum: weighted sum over total weight, text groups multi-testcase groups and drops the nil group' do
    sub = score(build(:sum))
    assert_equal 'done', sub.status
    assert_equal BigDecimal('39.130435'), sub.points # 45 / 115 * 100
    assert_equal '[P-][sP][T!]', sub.grader_comment
    assert_equal 1000, sub.max_runtime
    assert_equal 400, sub.peak_memory
  end

  test 'group_min: the minimum of each group (min weight in the group), the nil group counts as a group' do
    sub = score(build(:group_min))
    assert_equal BigDecimal('30'), sub.points # (5*1 + 10*0 + 20*0.5 + 15*0) / (5 + 10 + 20 + 15) * 100
    assert_equal '[P-][sP][T!]', sub.grader_comment
    assert_equal 1000, sub.max_runtime
    assert_equal 400, sub.peak_memory
  end

  test 'raw_sum: the literal sum of the scores, a nil score counts as 0' do
    sub = score(build(:raw_sum))
    assert_equal BigDecimal('3.5'), sub.points
    assert_equal '[P-][sP][T!]', sub.grader_comment
  end

  test 'a group of one testcase is written without brackets' do
    rows = [[1, 10, 'x', :correct, 1, 1, 1], [2, 10, 'y', :wrong, 0, 1, 1]]
    sub = score(build(:sum, rows))
    assert_equal 'P-', sub.grader_comment
    assert_equal BigDecimal('50'), sub.points
  end

  test 'a score above the points column is stored at the column maximum' do
    sub = score(build(:raw_sum, [[1, 1, 'x', :correct, 9_000_000_000, 1, 1], [1, 1, 'y', :correct, 9_000_000_000, 1, 1]]))
    assert_equal BigDecimal('9999999999.999999'), sub.points
  end

  test 'sum and group_min with all weights zero raise the grading error of today' do
    %i[sum group_min].each do |type|
      @sub.evaluations.delete_all
      ds = build(type, [[1, 0, 'x', :correct, 1, 1, 1], [2, 0, 'y', :correct, 1, 1, 1]])
      sub = Submission.find(@sub.id)
      err = assert_raises(GraderError) { Scorer.new('pin-worker', 97).process(sub, ds) }
      assert_equal "All testcase weights are zero for Sub ##{@sub.id}", err.message
      assert_equal @sub.id, err.submission_id
    end
  end

  test 'evaluations missing is a grading error for the submission' do
    ds = build(:sum)
    Evaluation.where(submission_id: @sub.id).limit(1).destroy_all
    result = Scorer.new('pin-worker', 97).process(Submission.find(@sub.id), ds)
    assert_equal :error, result.status
    @sub.reload
    assert_equal 'grader_error', @sub.status
    assert_equal 'Evaluations are missing, please rejudge.', @sub.grader_comment
  end

  # Code names inside a group are ordered by MySQL (utf8mb4_0900_ai_ci), not by
  # Ruby: `a_1` before `a1`, `1_2` before `10`. Created out of id order.
  CODE_ORDER_ROWS = [
    [1, 10, '10',  :correct,    1, 1, 1],
    [1, 10, 'a1',  :wrong,      0, 1, 1],
    [1, 10, '1_2', :partial,    0.5, 1, 1],
    [1, 10, 'a_1', :time_limit, 0, 1, 1]
  ].freeze

  test 'the letters of a group follow MySQL\'s order of the code names' do
    sub = score(build(:sum, CODE_ORDER_ROWS))
    assert_equal '[sPT-]', sub.grader_comment
  end

  test 'every testcase without a group fails as the legacy scorer did: NoGroup propagates out of the Scorer, not a GraderError' do
    %i[sum group_min raw_sum].each do |type|
      @sub.evaluations.delete_all
      ds = build(type, [[nil, 10, 'x', :correct, 1, 1, 1], [nil, 10, 'y', :wrong, 0, 1, 1]])
      sub = Submission.find(@sub.id)
      err = assert_raises(ScoreMath::NoGroup, type.to_s) { Scorer.new('pin-worker', 97).process(sub, ds) }
      refute_kind_of GraderError, err
      assert_equal 'the scoring needs a testcase group and found none to use', err.message
    end
  end
end
