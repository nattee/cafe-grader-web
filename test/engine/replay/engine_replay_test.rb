require 'test_helper'

class Replay::EngineReplayTest < ActiveSupport::TestCase
  E = Replay::EngineReplay

  def record(id, gc: 'PP', points: '100', testcases: nil, error: nil)
    testcases ||= gc.chars.each_with_index.map { |c, i| { testcase_id: i + 1, result: c == 'P' ? 'correct' : 'wrong', score: c == 'P' ? '1.0' : '0.0' } }
    { submission_id: id, dataset_id: 1, language: 'cpp', evaluation_type: 'default',
      stored: { points: points, grader_comment: gc, status: 'done' },
      fresh: { points: points, grader_comment: gc, status: 'done' }, testcases: testcases, error: error }
  end

  test 'identical runs are all exact' do
    base = [record(1), record(2, gc: 'P-', points: '50')]
    r = E.compare(base, base.map(&:deep_dup))
    assert_equal [2, 0, 0, 0, 0], r.values_at(:exact, :benign, :mismatch, :structural, :errored)
    assert_empty r[:details]
  end

  test 'a time limit that became a pass is benign' do
    old = record(1, gc: 'PT', points: '50', testcases: [{ testcase_id: 1, result: 'correct', score: '1.0' }, { testcase_id: 2, result: 'time_limit', score: nil }])
    new = record(1, gc: 'PP', points: '100')
    r = E.compare([old], [new])
    assert_equal 1, r[:benign]
    assert_equal 0, r[:mismatch]
  end

  test 'a changed score is a mismatch and names the submission' do
    old = record(7)
    new = record(7)
    new[:fresh][:points] = '90'
    r = E.compare([old], [new])
    assert_equal 1, r[:mismatch]
    assert_equal 7, r[:details].first[:submission_id]
  end

  test 'a changed per-testcase score with equal grading strings is a mismatch' do
    old = record(7)
    new = record(7)
    new[:testcases][0][:score] = '0.5'
    assert_equal 1, E.compare([old], [new])[:mismatch]
  end

  test 'a submission missing from the new run is structural' do
    r = E.compare([record(1)], [])
    assert_equal 1, r[:structural]
    assert_equal 1, r[:details].first[:submission_id]
  end

  test 'an error in both runs is not counted as new, an error only in the new run is' do
    both = E.compare([record(1, error: 'X: boom')], [record(1, error: 'X: boom')])
    assert_equal 0, both[:errored]
    assert_equal 1, both[:known_errors]
    fresh = E.compare([record(1)], [record(1, error: 'X: boom')])
    assert_equal 1, fresh[:errored]
  end

  test 'compare reads records that went through JSON' do
    base = [record(1)]
    back = JSON.parse(JSON.generate(base))
    assert_equal 1, E.compare(back, back)[:exact]
  end

  class FakeSmoke
    def initialize(sub, box_id:)
      @sub = sub
      @box = box_id
    end

    def run
      raise 'boom' if @sub.id == -1
      EngineSmoke::Report.new(
        submission_id: @sub.id, dataset_id: 5,
        before: { status: 'done', points: 40.to_d, grader_comment: 'P-' },
        after: { status: 'done', points: 100.to_d, grader_comment: 'PP' },
        evaluations: [{ testcase_id: 1, result: 'correct', score: 1.to_d }],
        evaluations_before: [])
    end
  end

  test 'run builds one record per submission from the smoke report and yields each' do
    sub = submissions(:add1_by_admin)
    seen = []
    records = E.new(box_id: 99, smoke: FakeSmoke).run([sub]) { |r| seen << r[:submission_id] }
    r = records.first
    assert_equal [sub.id], seen
    assert_equal sub.id, r[:submission_id]
    assert_equal 5, r[:dataset_id]
    assert_equal({ points: '40.0', grader_comment: 'P-', status: 'done' }, r[:stored])
    assert_equal 'PP', r[:fresh][:grader_comment]
    assert_equal [{ testcase_id: 1, result: 'correct', score: '1.0' }], r[:testcases]
    assert_nil r[:error]
  end

  test 'run records an error instead of raising' do
    sub = submissions(:add1_by_admin)
    sub.id = -1
    r = E.new(smoke: FakeSmoke).run([sub]).first
    assert_equal 'RuntimeError: boom', r[:error]
  end

  test 'sample skips datasets whose files are not local and says how many' do
    report = {}
    subs = E.sample(per_group: 5, report: report)
    assert_kind_of Array, subs
    assert report[:skipped_files] >= 0
    assert_equal subs.map(&:id), E.sample(per_group: 5).map(&:id), 'same arguments, same submissions'
  end
end
