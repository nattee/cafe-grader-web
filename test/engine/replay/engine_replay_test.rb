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

  test 'a testcase that flipped to time_limit is counted as timing, not mismatch' do
    old = record(1)
    new = record(1, gc: 'PT', points: '50', testcases: [{ testcase_id: 1, result: 'correct', score: '1.0' }, { testcase_id: 2, result: 'time_limit', score: nil }])
    r = E.compare([old], [new])
    assert_equal [1, 0], r.values_at(:timing, :mismatch)
    assert_equal :timing, r[:details].first[:verdict]
  end

  test 'one timing and one mismatch: the submission is a mismatch' do
    old = record(1, gc: 'PPP')
    new = record(1, gc: 'T-P', points: '30', testcases: [{ testcase_id: 1, result: 'time_limit', score: nil }, { testcase_id: 2, result: 'wrong', score: '0.0' }, { testcase_id: 3, result: 'correct', score: '1.0' }])
    r = E.compare([old], [new])
    assert_equal [0, 1], r.values_at(:timing, :mismatch)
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

  test 'a different status is a mismatch even when everything else is equal' do
    old = record(3)
    new = record(3)
    new[:fresh][:status] = 'grader_error'
    r = E.compare([old], [new])
    assert_equal 1, r[:mismatch]
    assert_equal 'status differs', r[:details].first[:note]
  end

  test 'a baseline error that is gone in the new run is recovered, not a failure' do
    r = E.compare([record(1, error: 'X: boom')], [record(1)])
    assert_equal [1, 0, 0, 0], r.values_at(:recovered, :errored, :mismatch, :known_errors)
    assert_equal :recovered, r[:details].first[:verdict]
  end

  test 'a baseline submission missing from the new run is structural, even with a baseline error' do
    assert_equal 1, E.compare([record(1, error: 'X: boom')], [])[:structural]
  end

  test 'run turns a failure while building the record into an error record' do
    sub = submissions(:add1_by_admin)
    sub.define_singleton_method(:problem) { raise 'no problem' }
    r = E.new(smoke: FakeSmoke).run([sub]).first
    assert_equal 'RuntimeError: no problem', r[:error]
    assert_equal sub.id, r[:submission_id]
  end

  # sampling, on the fixtures: add1_by_admin is a done, regular submission
  # graded_at has whole seconds while the fixtures' datasets.updated_at keeps
  # microseconds from the moment they were loaded: in a run of this file alone
  # both fall in the same second and the sampler took the grade for older than
  # its dataset. The dataset is dated an hour back so the grade is newer.
  def sampled_problem_dataset
    sub = submissions(:add1_by_admin)
    sub.update_columns(status: Submission.statuses[:done], points: 40, graded_at: Time.current)
    ds = sub.problem.live_dataset
    ds.update_columns(updated_at: 1.hour.ago)
    [sub, sub.problem, ds]
  end

  test 'sample is deterministic and finds the fixture submission' do
    sub, = sampled_problem_dataset
    a = E.sample(languages: [sub.language.name], per_group: 5)
    assert_includes a.map(&:id), sub.id
    assert_equal a.map(&:id), E.sample(languages: [sub.language.name], per_group: 5).map(&:id)
  end

  test 'a dataset with a blob file missing from storage is skipped and counted' do
    sub, _problem, ds = sampled_problem_dataset
    blob = ActiveStorage::Blob.create!(key: 'no-such-file-on-disk', filename: 'x.in', byte_size: 1, checksum: 'x', content_type: 'text/plain')
    ActiveStorage::Attachment.insert_all([{ name: 'inp_file', record_type: 'Testcase', record_id: ds.testcases.first.id, blob_id: blob.id, created_at: Time.current }])
    report = {}
    subs = E.sample(languages: [sub.language.name], per_group: 5, report: report)
    assert_not_includes subs.map(&:id), sub.id
    assert_operator report[:skipped_files], :>=, 1
    cov = report[:coverage][sub.language.name]
    assert_operator cov[:problems_total], :>, cov[:problems_with_files]
  end

  test 'a network dataset is skipped and counted' do
    sub, _problem, ds = sampled_problem_dataset
    ds.update_columns(network_access: true)
    report = {}
    subs = E.sample(languages: [sub.language.name], per_group: 5, report: report)
    assert_not_includes subs.map(&:id), sub.id
    assert_operator report[:skipped_network], :>=, 1
  end

  test 'with evaluation types the unit is the problem and coverage is reported per type' do
    sub, _problem, ds = sampled_problem_dataset
    type = ds.evaluation_type
    report = {}
    subs = E.sample(evaluation_types: [type], per_problem: 1, report: report)
    assert_includes subs.map(&:id), sub.id
    cov = report[:coverage][type]
    assert_equal subs.size, cov[:submissions]
    assert_equal cov[:problems_with_files], cov[:problems_with_submissions] + cov[:problems_without_submissions]
  end

  test 'unknown language and type names are warned about' do
    report = {}
    E.sample(languages: ['nope'], per_group: 1, report: report)
    E.sample(evaluation_types: ['nope'], report: report2 = {})
    assert_match(/unknown language/, report[:warnings].first)
    assert_match(/unknown evaluation type/, report2[:warnings].first)
  end

  test 'usable_submissions drops a submission whose language the problem no longer accepts' do
    sub, problem, = sampled_problem_dataset
    lang = sub.language
    assert_includes E.usable_submissions(problem, [lang.name], 5).map(&:id), sub.id
    other = Language.where.not(id: lang.id).first
    problem.update_columns(permitted_lang: other.name)
    assert_not_includes E.usable_submissions(problem, [lang.name], 5).map(&:id), sub.id
  end
end
