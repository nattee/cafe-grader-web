require "test_helper"

class Replay::ReplayDiffTest < ActiveSupport::TestCase
  D = Replay::ReplayDiff

  test "identical grading is exact" do
    r = D.classify("PPP-P", 80, "PPP-P", 80)
    assert_equal :exact, r[:verdict]
    assert_empty r[:positions]
  end

  test "only T->P and x->P upgrades are benign" do
    r = D.classify("TxP", 33, "PPP", 100)
    assert_equal :benign, r[:verdict]
    assert_equal 2, r[:positions].size
    assert r[:positions].all? { |p| p[:kind] == :benign }
  end

  test "P->T (or any other change) is a mismatch" do
    r = D.classify("PPP", 100, "PPT", 66)
    assert_equal :mismatch, r[:verdict]
    assert_equal({ i: 2, from: "P", to: "T", kind: :mismatch }, r[:positions].first)
  end

  test "wrong-answer flip is a mismatch, not benign" do
    r = D.classify("P-P", 66, "PPP", 100)   # -  ->  P is NOT in the benign set
    assert_equal :mismatch, r[:verdict]
  end

  test "different lengths are structural" do
    r = D.classify("PPP", 100, "PP", 100)
    assert_equal :structural, r[:verdict]
    assert_match(/length differs/, r[:note])
  end

  test "a benign and a mismatch transition together roll up to mismatch" do
    r = D.classify("TP-", 50, "PPx", 50)   # T->P benign, but -->x is a mismatch
    assert_equal :mismatch, r[:verdict]
    kinds = r[:positions].map { |p| p[:kind] }
    assert_includes kinds, :benign
    assert_includes kinds, :mismatch
  end

  test 'equal grading strings with different points are a mismatch' do
    d = Replay::ReplayDiff.classify('PP-', 66.67, 'PP-', 60)
    assert_equal :mismatch, d[:verdict]
    assert_equal 'points differ', d[:note]
  end

  test 'a benign position may raise the points' do
    assert_equal :benign, Replay::ReplayDiff.classify('PT', 50, 'PP', 100)[:verdict]
  end

  test 'points equal as decimals are exact' do
    assert_equal :exact, Replay::ReplayDiff.classify('PP', 100, 'PP', BigDecimal('100.0'))[:verdict]
  end

  test 'per-testcase: a score change with the same result is a mismatch' do
    before = [{testcase_id: 1, result: 'partial', score: 0.5.to_d}]
    after  = [{testcase_id: 1, result: 'partial', score: 0.4.to_d}]
    assert_equal [:mismatch], Replay::ReplayDiff.classify_testcases(before, after).map { |r| r[:kind] }
  end

  test 'per-testcase: time_limit to correct is benign, wrong to correct is not' do
    kinds = Replay::ReplayDiff.classify_testcases(
      [{testcase_id: 1, result: 'time_limit', score: nil}, {testcase_id: 2, result: 'wrong', score: 0.to_d}],
      [{testcase_id: 1, result: 'correct', score: 1.to_d}, {testcase_id: 2, result: 'correct', score: 1.to_d}]
    ).map { |r| r[:kind] }
    assert_equal %i[benign mismatch], kinds
  end

  test 'per-testcase: a testcase present on one side only is structural' do
    assert_equal [:structural], Replay::ReplayDiff.classify_testcases([], [{testcase_id: 1, result: 'correct', score: 1.to_d}]).map { |r| r[:kind] }
  end

  test 'per-testcase: identical rows give nothing' do
    rows = [{testcase_id: 1, result: 'correct', score: 1.to_d}]
    assert_empty Replay::ReplayDiff.classify_testcases(rows, rows.dup)
  end
end
