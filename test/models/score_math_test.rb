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

  test 'the grading text brackets groups of several, drops the nil group, and does not depend on the order of the rows' do
    assert_equal '[P-][sP][T!]', ScoreMath.grading_text(ROWS)
    assert_equal '[P-][sP][T!]', ScoreMath.grading_text(ROWS.reverse)
    assert_equal '', ScoreMath.grading_text([])
  end

  test 'rows sort by group, code name, testcase id, nil first, as the evaluations query did' do
    rows = [row(3, 2, 1, 'b', 'correct', 1), row(2, 1, 1, 'B', 'wrong', 0), row(1, 1, 1, 'a', 'correct', 1), row(9, 1, 1, 'B', 'partial', 0.5)]
    assert_equal [1, 2, 9, 3], ScoreMath.sorted(rows).map { |r| r[:testcase_id] }
  end

  test 'all weights zero raises ZeroWeight for sum and group_min, not for raw_sum' do
    rows = [row(1, 1, 0, 'a', 'correct', 1), row(2, 2, nil, 'b', 'correct', 1)]
    assert_raises(ScoreMath::ZeroWeight) { ScoreMath.points('sum', rows) }
    assert_raises(ScoreMath::ZeroWeight) { ScoreMath.points('group_min', rows) }
    assert_equal 2, ScoreMath.points('raw_sum', rows)
  end

  test 'group_min with no group at all scores the testcases as one group' do
    rows = [row(1, nil, 10, 'a', 'correct', 1), row(2, nil, 10, 'b', 'wrong', 0)]
    assert_equal 0, ScoreMath.points('group_min', rows)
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
end
