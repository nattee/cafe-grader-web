require 'test_helper'

# Complete and release: spec 7.8 T5-T8, T16, T17. Each test is named by its row.
class JudgePoolCompleteTest < ActiveSupport::TestCase
  include JudgeCompleteHelpers

  test 'T6: done scores from the snapshot and a repeated complete is a no-op' do
    job, token = leased_and_run(result: 'correct')
    r = complete(job, token, outcome: 'done', max_runtime_ms: 812, peak_memory_kb: 10_240)
    assert_equal 200, r.status
    sub = Submission.find(job.arg)
    assert_equal 'done', sub.status
    assert_equal 100, sub.points
    assert job.reload.success?
    assert_equal token, job.lease_token # the finished job keeps its token
    graded_at = sub.graded_at
    travel 5.seconds do
      assert_equal 200, complete(job, token, outcome: 'done').status
      assert_equal graded_at, sub.reload.graded_at
    end
    assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'completed').count
    ev = JudgeJobEvent.find_by(job_id: job.id, event_type: 'completed')
    assert_equal({ 'outcome' => 'done', 'max_runtime_ms' => 812, 'peak_memory_kb' => 10_240 }, ev.payload)
    assert_equal 1, job.attempts
    assert_equal 0, job.spent_attempts
  end

  test 'T6: the legacy final write is reproduced: status, points, text, graded_at, max runtime and peak memory' do
    job, token = leased_and_run(result: 'wrong')
    complete(job, token, outcome: 'done')
    sub = Submission.find(job.arg)
    assert_equal 'done', sub.status
    assert_equal 0, sub.points
    assert_equal '[--]', sub.grader_comment
    assert_not_nil sub.graded_at
    assert_equal 11, sub.max_runtime
    assert_equal 101, sub.peak_memory
  end

  test 'a repeated complete with another outcome is not the idempotent case' do
    job, token = leased_and_run(result: 'correct')
    complete(job, token, outcome: 'done')
    assert_equal 409, complete(job, token, outcome: 'compilation_error').status
  end

  test 'a repeated complete from another worker is 409' do
    job, token = leased_and_run(result: 'correct')
    complete(job, token, outcome: 'done')
    assert_equal 409, complete(job, token, outcome: 'done', worker: @other).status
  end

  test 'T6: a snapshot with no testcases is done, 0 points, No testcase' do
    sub, ds = poolable_submission
    ds.testcases.destroy_all
    env = JudgePool::EnvelopeStore.build(sub, ds, priority: 0)
    assert_empty env.dig('dataset', 'testcases')
    env['job']['requires'] = ['lang:cpp']
    job = Job.add_grade_job(sub, ds, 0, envelope: env)
    job.update_columns(requires: ['lang:cpp'])
    sub.update_columns(current_job_id: job.id)
    job, token = leased(job)
    assert_equal 200, complete(job, token, outcome: 'done').status
    sub.reload
    assert_equal 'done', sub.status
    assert_equal 0, sub.points
    assert_equal 'No testcase', sub.grader_comment
  end

  test 'T6a: results missing is a 422 that lists the ids and changes nothing' do
    job, token = leased_and_run(result: 'correct', upto: 1)
    ids = snapshot_ids(job)
    before = [Submission.find(job.arg).attributes, Job.find(job.id).attributes, JudgeJobEvent.count, Evaluation.count]
    r = complete(job, token, outcome: 'done')
    assert_equal 422, r.status
    assert_equal 'results missing', r.body[:error]
    assert_equal ids.drop(1), r.body[:missing]
    after = [Submission.find(job.arg).attributes, Job.find(job.id).attributes, JudgeJobEvent.count, Evaluation.count]
    assert_equal before, after
    assert job.reload.process?
  end

  test 'T6a: the list of missing ids is bounded' do
    job, token = leased_and_run(result: 'correct')
    extra = Array.new(150) { |i| Testcase.create!(problem_id: @ds.problem_id, dataset_id: @ds.id, num: 1000 + i, group: 9, weight: 0, input: 'i', sol: 's').id }
    env = job.envelope.deep_dup
    env['dataset']['testcases'] += extra.map { |id| { 'id' => id, 'num' => id, 'code_name' => nil, 'group' => 9, 'weight' => 0 } }
    job.update_columns(envelope: env)
    r = complete(job, token, outcome: 'done')
    assert_equal 422, r.status
    assert_equal JudgePool::Complete::MAX_MISSING_LISTED, r.body[:missing].size
  end

  test 'T6b: all weights zero ends the job with the scorer\'s message, answered 200' do
    job, token = leased_and_run(result: 'correct')
    env = job.envelope.deep_dup
    env['dataset']['testcases'].each { |t| t['weight'] = 0 }
    job.update_columns(envelope: env)
    r = complete(job, token, outcome: 'done')
    assert_equal 200, r.status
    sub = Submission.find(job.arg)
    msg = "All testcase weights are zero for Sub ##{sub.id}"
    assert job.reload.error?
    assert_equal msg, job.result
    assert_equal 'grader_error', sub.status
    assert_equal msg, sub.grader_comment
    assert_equal 0, sub.points
  end

  test 'T7: a testcase added to the live dataset starts a new generation' do
    job, token = leased_and_run(result: 'correct')
    ds = Dataset.find(job.dataset_id)
    ds.testcases.create!(problem_id: ds.problem_id, num: 99, weight: 10, group: 1, input: 'i', sol: 's')
    r = complete(job, token, outcome: 'done')
    assert_equal 200, r.status
    assert r.body[:regraded]
    assert job.reload.error?
    assert_equal 'dataset changed during grading', job.result
    sub = Submission.find(job.arg)
    refute_equal job.id, sub.current_job_id
    assert_equal 'submitted', sub.status
    assert_empty sub.evaluations
  end

  test 'T7: with the dial at 100 the new generation is a grade job with a fresh snapshot' do
    GraderConfiguration.where(key: 'judge.pool_share').update_all(value: '100')
    job, token = leased_and_run(result: 'correct')
    ds = Dataset.find(job.dataset_id)
    added = ds.testcases.create!(problem_id: ds.problem_id, num: 99, weight: 10, group: 1, input: 'i', sol: 's')
    added.inp_file.attach(io: StringIO.new('i'), filename: 'in.txt')
    added.ans_file.attach(io: StringIO.new('s'), filename: 'ans.txt')
    assert complete(job, token, outcome: 'done').body[:regraded]
    newer = Job.find(Submission.find(job.arg).current_job_id)
    assert newer.jt_grade?
    assert newer.wait?
    assert_includes snapshot_ids(newer), added.id
  end

  test 'T7 before T6a: a testcase deleted mid-job starts a new generation, not a 422' do
    job, token = leased
    tcs = snapshot_ids(job)
    Testcase.find(tcs.first).destroy
    progress(job, token, tcs.each_with_index.map { |id, i| { seq: i + 1, type: 'testcase', testcase_id: id, result: 'correct', score: 1 } })
    assert complete(job, token, outcome: 'done').body[:regraded]
    assert job.reload.error?
  end

  test 'T7: a shadow job just ends, with no new job and no write to the submission' do
    job, token = leased_and_run(result: 'correct')
    job.update_columns(shadow: true)
    sub = Submission.find(job.arg)
    status = sub.status
    ds = Dataset.find(job.dataset_id)
    ds.testcases.create!(problem_id: ds.problem_id, num: 99, weight: 10, group: 1, input: 'i', sol: 's')
    jobs = Job.count
    r = complete(job, token, outcome: 'done')
    assert_equal 200, r.status
    assert_not r.body[:regraded]
    assert job.reload.error?
    assert_equal jobs, Job.count
    assert_equal status, sub.reload.status
  end

  test 'T6: a shadow job completes without writing the live submission' do
    job, token = leased
    job.update_columns(shadow: true)
    sub = Submission.find(job.arg)
    before = sub.attributes
    assert_equal 200, complete(job, token, outcome: 'done').status
    assert job.reload.success?
    assert_equal before, sub.reload.attributes
  end

  test 'T8: compilation_error completes after a failed compile, and is refused without one' do
    job, token = leased
    r = complete(job, token, outcome: 'compilation_error')
    assert_equal 422, r.status
    assert job.reload.process?
    progress(job, token, [{ seq: 1, type: 'compiled', ok: false, compiler_message: 'error: x' }])
    assert_equal 200, complete(job, token, outcome: 'compilation_error').status
    assert job.reload.success?
    sub = Submission.find(job.arg)
    assert_equal 'compilation_error', sub.status
    assert_equal 'error: x', sub.compiler_message
    assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'completed').count
    assert_equal 200, complete(job, token, outcome: 'compilation_error').status # repeated
  end

  test 'T5: a complete with a stale lease is 409 and writes nothing' do
    job, token = leased_and_run(result: 'correct')
    events = JudgeJobEvent.count
    sub_attrs = Submission.find(job.arg).attributes
    assert_equal 409, complete(job, 'x' * 32, outcome: 'done').status
    assert_equal 409, complete(job, token, outcome: 'done', worker: @other).status
    assert_equal 409, complete(job, nil, outcome: 'done').status
    job.update_columns(deadline_at: 1.minute.ago)
    assert_equal 409, complete(job, token, outcome: 'done').status
    assert job.reload.process?
    assert_equal events, JudgeJobEvent.count
    assert_equal sub_attrs, Submission.find(job.arg).attributes
  end

  test 'T16: after a rejudge the old job\'s complete is 409 and none of its rows survive' do
    job, token = leased_and_run(result: 'wrong')
    sub = Submission.find(job.arg)
    sub.add_judge_job(Dataset.find(job.dataset_id))
    assert_equal 409, complete(job, token, outcome: 'done').status
    assert_empty sub.reload.evaluations
    assert_equal 'submitted', sub.status
  end

  test 'a rejudge between the claim and a failure report leaves the submission alone' do
    job, token = leased
    sub = Submission.find(job.arg)
    sub.add_judge_job(Dataset.find(job.dataset_id))
    r = complete(job, token, outcome: 'infrastructure_error', failure: { class: 'agent_exception', phase: 'run', message: 'x' })
    assert_equal 409, r.status
    assert_equal 'submitted', sub.reload.status
    assert_nil sub.grader_comment
  end

  test 'T17: release returns the job unspent and clean' do
    job, token = leased_and_run(result: 'correct', upto: 1)
    assert_equal 200, release(job, token)
    job.reload
    assert job.wait?
    assert_equal 1, job.attempts # the claims; a release never takes one back
    assert_equal 0, job.spent_attempts
    assert_empty job.excluded_worker_ids
    assert_empty Evaluation.where(submission_id: job.arg)
    assert_equal 'submitted', Submission.find(job.arg).status
    assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'released').count
    assert_equal @worker.id, job.judge_worker_id # kept for the timeline
  end

  test 'T17: release with a stale lease is 409 and writes nothing' do
    job, token = leased_and_run(result: 'correct', upto: 1)
    assert_equal 409, release(job, 'y' * 32)
    assert_equal 409, release(job, token, worker: @other)
    assert job.reload.process?
    assert_equal 1, Evaluation.where(submission_id: job.arg).count
    assert_equal 0, JudgeJobEvent.where(job_id: job.id, event_type: 'released').count
  end

  test 'a released job can be claimed again at once' do
    job, token = leased_and_run(result: 'correct', upto: 1)
    release(job, token)
    job2, token2 = leased(job)
    refute_equal token, token2
    assert_equal 2, job2.attempts
  end

  test 'a complete that fails at its last write rolls back whole: the score is not left behind' do
    job, token = leased_and_run(result: 'correct')
    attrs = Submission.find(job.arg).attributes
    JudgeJobEvent.stub(:append!, ->(*_a, **_k) { raise ActiveRecord::Deadlocked }) do
      assert_raises(ActiveRecord::Deadlocked) { complete(job, token, outcome: 'done') }
    end
    assert job.reload.process?
    assert_equal attrs, Submission.find(job.arg).attributes
    assert_equal 200, complete(job, token, outcome: 'done').status # the agent's retry lands
  end

  test 'a submission that cannot be saved ends the job as an error with its reason, answered 200' do
    job, token = leased_and_run(result: 'correct')
    Submission.where(id: job.arg).update_all(source: 'x' * 1_000_001) # over the model's length limit: the final update is refused
    r = complete(job, token, outcome: 'done')
    assert_equal 200, r.status
    job.reload
    assert job.error?
    assert_match(/\Asubmission could not be saved: /, job.result)
    assert_operator job.result.length, :<=, 255
    ev = JudgeJobEvent.find_by(job_id: job.id, event_type: 'completed')
    assert_equal job.result, ev.payload['result']
    assert_equal 'compilation_success', Submission.find(job.arg).status # not scored
    assert_equal 409, complete(job, token, outcome: 'done').status # over: nothing to retry
  end

  test 'T6b: every testcase without a group ends like zero weights, with the scorer\'s message' do
    job, token = leased_and_run(result: 'correct')
    env = job.envelope.deep_dup
    env['dataset']['testcases'].each { |t| t['group'] = nil }
    env['dataset']['score_type'] = 'group_min'
    job.update_columns(envelope: env)
    assert_equal 200, complete(job, token, outcome: 'done').status
    sub = Submission.find(job.arg)
    assert job.reload.error?
    assert_equal "the scoring needs a testcase group and found none to use (Sub ##{sub.id})", job.result
    assert_equal 'grader_error', sub.status
    assert_equal job.result, sub.grader_comment
  end

  test 'T16: release after a rejudge is 409 and writes nothing' do
    job, token = leased_and_run(result: 'correct', upto: 1)
    Submission.find(job.arg).add_judge_job(Dataset.find(job.dataset_id))
    events = JudgeJobEvent.count
    assert_equal 409, release(job, token)
    assert_equal events, JudgeJobEvent.count
    assert job.reload.error?
    assert_equal 1, job.attempts
  end
end
