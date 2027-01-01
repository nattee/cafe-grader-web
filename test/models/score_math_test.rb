require 'test_helper'

# ScoreMath on plain rows gives the numbers test/engine/scorer_pin_test.rb pins
# for the legacy Scorer (same data, same expectations).
class ScoreMathTest < ActiveSupport::TestCase
  def row(tc, group, weight, code, result, score)
    { testcase_id: tc, group: group, code_name: code, weight: weight, score: score, result: result }
  end

  ROWS = [
    [1, nil, 5,  'a',  'correct',      1],
    [2, 1,   10, 'b1', 'correct',      1],
    [3, 1,   30, 'b2', 'wrong',        nil],
    [4, 2,   20, 'c1', 'partial',      0.5],
    [5, 2,   20, 'c2', 'correct',      1],
    [6, 3,   15, 'd1', 'time_limit',   0],
    [7, 3,   15, 'd2', 'grader_error', nil]
  ].map { |a| { testcase_id: a[0], group: a[1], weight: a[2], code_name: a[3], result: a[4], score: a[5] } }.freeze

  test 'sum' do
    assert_equal BigDecimal('39.130435'), ScoreMath.points('sum', ROWS).round(6)
  end

  test 'group_min' do
    assert_equal BigDecimal('30'), ScoreMath.points('group_min', ROWS)
  end

  test 'raw_sum' do
    assert_equal BigDecimal('3.5'), ScoreMath.points(:raw_sum, ROWS)
  end

  test 'the grading text brackets groups of several and drops the nil group' do
    assert_equal '[P-][sP][T!]', ScoreMath.grading_text(ROWS)
    assert_equal '', ScoreMath.grading_text([])
  end

  test 'ScoreMath takes its rows in the order given and never sorts' do
    rows = [row(2, 1, 1, 'b', 'wrong', 0), row(1, 1, 1, 'a', 'correct', 1)]
    assert_equal '[-P]', ScoreMath.grading_text(rows)
  end

  test 'the result codes are the Evaluation ones' do
    assert_equal Evaluation::RESULT_CODE, Evaluation.results.keys.map { |k| ScoreMath::RESULT_CODE[k] }
  end

  test 'all weights zero raises ZeroWeight for sum and group_min, not for raw_sum' do
    rows = [row(1, 1, 0, 'a', 'correct', 1), row(2, 2, nil, 'b', 'correct', 1)]
    assert_raises(ScoreMath::ZeroWeight) { ScoreMath.points('sum', rows) }
    assert_raises(ScoreMath::ZeroWeight) { ScoreMath.points('group_min', rows) }
    assert_equal 2, ScoreMath.points('raw_sum', rows)
  end

  test 'every testcase without a group raises NoGroup in group_min and in the grading text (as the legacy scorer failed)' do
    rows = [row(1, nil, 10, 'a', 'correct', 1), row(2, nil, 10, 'b', 'wrong', 0)]
    assert_raises(ScoreMath::NoGroup) { ScoreMath.points('group_min', rows) }
    assert_raises(ScoreMath::NoGroup) { ScoreMath.grading_text(rows) }
    assert_equal 1, ScoreMath.points('raw_sum', rows)
    assert_equal 50, ScoreMath.points('sum', rows)
  end

  test 'a nil group first with no group above 0 is the same failure' do
    rows = [row(1, nil, 10, 'a', 'correct', 1), row(2, 0, 10, 'b', 'wrong', 0)]
    assert_raises(ScoreMath::NoGroup) { ScoreMath.grading_text(rows) }
    assert_raises(ScoreMath::NoGroup) { ScoreMath.points('group_min', rows) }
  end

  test 'group_min of no rows is 0' do
    assert_equal 0, ScoreMath.points('group_min', [])
  end

  test 'normalize clamps to the column bounds and keeps nil' do
    max = ScoreMath.max_points(precision: 16, scale: 6)
    assert_equal BigDecimal('9999999999.999999'), max
    assert_equal max, ScoreMath.normalize_point_for_storage(BigDecimal('1e12'), max)
    assert_equal(-max, ScoreMath.normalize_point_for_storage(BigDecimal('-1e12'), max))
    assert_nil ScoreMath.normalize_point_for_storage(nil, max)
    assert_equal ScoreMath::FALLBACK_POINTS_MAX, ScoreMath.max_points
  end

  test 'RESULT_CODE agrees with Evaluation::RESULT_CODE for every result' do
    from_model = Evaluation.results.to_h { |key, num| [key, Evaluation::RESULT_CODE[num]] }
    assert_equal from_model, ScoreMath::RESULT_CODE
  end
end
