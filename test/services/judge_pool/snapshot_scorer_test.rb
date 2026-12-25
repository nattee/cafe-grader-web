require 'test_helper'

class JudgePoolSnapshotScorerTest < ActiveSupport::TestCase
  def envelope(testcases, score_type: 'sum')
    { 'dataset' => { 'score_type' => score_type, 'testcases' => testcases } }
  end

  def tc(id, group, weight, code) = { 'id' => id, 'group' => group, 'weight' => weight, 'code_name' => code }

  def res(id, result, score, time = 5, mem = 50) = { testcase_id: id, result: result, score: score, time: time, memory: mem }

  test 'the snapshot weights decide; the live testcases are read only for the order of their code names' do
    env = envelope([tc(1, 1, 90, 'a'), tc(2, 1, 10, 'b')])
    out = JudgePool::SnapshotScorer.new(env, [res(1, 'correct', 1, 7, 70), res(2, 'wrong', 0, 9, 20)]).call
    assert_equal BigDecimal('90'), out[:points]
    assert_equal '[P-]', out[:grading_text]
    assert_equal 9, out[:max_time]
    assert_equal 70, out[:max_mem]
  end

  test 'a live weight changed after the job was queued does not move the points' do
    sub, ds = poolable_submission
    env = JudgePool::EnvelopeStore.build(sub, ds, priority: 0)
    results = env.dig('dataset', 'testcases').map { |t| res(t['id'], 'correct', 1) }
    results.first[:score] = 0
    results.first[:result] = 'wrong'
    before = JudgePool::SnapshotScorer.new(env, results).call[:points]
    ds.testcases.update_all(weight: 1)
    ds.testcases.first.update_columns(weight: 1_000)
    assert_equal before, JudgePool::SnapshotScorer.new(env, results).call[:points]
    assert_equal BigDecimal('50'), before
  end

  test 'no testcases is done with 0 points and No testcase' do
    out = JudgePool::SnapshotScorer.new(envelope([]), []).call
    assert_equal({ points: 0, grading_text: 'No testcase', max_time: nil, max_mem: nil }, out)
  end

  test 'a score above the column maximum is clamped' do
    env = envelope([tc(1, 1, 1, 'a'), tc(2, 1, 1, 'b')], score_type: 'raw_sum')
    out = JudgePool::SnapshotScorer.new(env, [res(1, 'correct', BigDecimal('9e9')), res(2, 'correct', BigDecimal('9e9'))]).call
    assert_equal BigDecimal('9999999999.999999'), out[:points]
  end

  test 'group_min takes its groups from the snapshot' do
    env = envelope([tc(1, 1, 10, 'a'), tc(2, 1, 10, 'b'), tc(3, 2, 30, 'c')], score_type: 'group_min')
    out = JudgePool::SnapshotScorer.new(env, [res(1, 'correct', 1), res(2, 'wrong', 0), res(3, 'correct', 1)]).call
    assert_equal BigDecimal('75'), out[:points] # (0 * 10 + 1 * 30) / 40 * 100
  end

  test 'all weights zero raises ZeroWeight' do
    env = envelope([tc(1, 1, 0, 'a')])
    assert_raises(ScoreMath::ZeroWeight) { JudgePool::SnapshotScorer.new(env, [res(1, 'correct', 1)]).call }
  end

  test 'the letters of a group follow MySQL\'s order of the code names, as the legacy scorer\'s query gave it' do
    sub, = poolable_submission
    ds = Dataset.create!(problem: sub.problem, name: 'order', score_type: :sum)
    names = [['10', 'correct'], ['a1', 'wrong'], ['1_2', 'partial'], ['a_1', 'time_limit']] # out of id order
    tcs = names.map.with_index do |(code, _), i|
      ds.testcases.create!(problem: sub.problem, num: i + 1, group: 1, weight: 10, code_name: code, input: 'i', sol: 's')
    end
    env = envelope(tcs.map { |t| tc(t.id, 1, 10, t.code_name) })
    results = tcs.zip(names).map { |t, (_, r)| res(t.id, r, 0) }
    assert_equal '[sPT-]', JudgePool::SnapshotScorer.new(env, results.each { |r| r[:score] = 0.5 if r[:result] == 'partial' }).call[:grading_text]
  end

  test 'every testcase without a group raises NoGroup' do
    env = envelope([tc(1, nil, 10, 'a')], score_type: 'group_min')
    assert_raises(ScoreMath::NoGroup) { JudgePool::SnapshotScorer.new(env, [res(1, 'correct', 1)]).call }
  end
end
