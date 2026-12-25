require 'test_helper'

# Lets a test run a heartbeat's renewal in the gap between the scan and the lock.
module SweepTestRenewal
  def sweep_one(id, *rest)
    Job.where(id: id).update_all(lease_expires_at: 100.seconds.from_now) if Thread.current[:sweep_test_renew]
    super
  end
end
JudgePool::Sweep.singleton_class.prepend(SweepTestRenewal)

class JudgePoolSweepTest < ActiveSupport::TestCase
  include JudgeCompleteHelpers

  setup { GraderConfiguration.where(key: 'judge.pool_share').update_all(value: '100') }

  def counts(h = {}) = { requeued: 0, failed: 0, converted: 0, ceiling: 0, errors: 0, remaining: 0 }.merge(h)

  test 'T12: an expired lease returns the job as the same generation with the same envelope' do
    job, _ = leased_and_run(result: 'correct', upto: 1)
    env = job.envelope
    job.update_columns(lease_expires_at: 1.second.ago)
    assert_equal counts(requeued: 1), JudgePool::Sweep.run!
    job.reload
    assert job.wait?
    assert_equal 1, job.attempts
    assert_equal 1, job.spent_attempts
    assert_equal env, job.envelope
    assert_equal job.id, Submission.find(job.arg).current_job_id
    assert_empty Evaluation.where(submission_id: job.arg)
    ev = JudgeJobEvent.where(job_id: job.id, event_type: 'swept').last
    assert_equal({ 'reason' => 'lease' }, ev.payload)
    assert_equal @worker.id, ev.judge_worker_id
  end

  test 'T12: the third expiry is a grading error' do
    job, _ = leased
    job.update_columns(spent_attempts: 2, lease_expires_at: 1.second.ago)
    assert_equal counts(failed: 1), JudgePool::Sweep.run!
    assert job.reload.error?
    assert_equal 1, job.attempts
    assert_equal 'grader_error', Submission.find(job.arg).status
  end

  test 'T12 then T5: the first worker\'s late progress is refused after a second worker claimed' do
    job, token = leased
    job.update_columns(lease_expires_at: 1.second.ago)
    JudgePool::Sweep.run!
    got = JudgePool::Claim.new(@other, max: 1, capabilities: %w[lang:cpp]).call
    assert_equal [job.id], got.map(&:id)
    token2 = got.first.lease_token
    assert_equal :lost, progress(job, token, [{ seq: 9, type: 'note', text: 'late' }])
    assert_equal :ok, progress(job, token2, [{ seq: 1, type: 'note', text: 'mine' }], worker: @other)
  end

  test 'T13: an expired lease after the dial went to 0 becomes a legacy generation' do
    job, _ = leased
    GraderConfiguration.where(key: 'judge.pool_share').update_all(value: '0')
    assert job.reload.process? # reconcile leaves a leased job
    job.update_columns(lease_expires_at: 1.second.ago)
    assert_equal counts(converted: 1), JudgePool::Sweep.run!
    assert job.reload.error?
    assert_equal 'converted to legacy', job.result
    assert Job.find(Submission.find(job.arg).current_job_id).jt_compile?
    assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'converted').count
  end

  test 'T14: a renewed lease does not save a job past its ceiling' do
    job, token = leased
    job.update_columns(deadline_at: 1.second.ago, lease_expires_at: 100.seconds.from_now)
    assert_equal counts(ceiling: 1), JudgePool::Sweep.run!
    job.reload
    assert job.wait?
    assert_equal 1, job.spent_attempts
    assert_includes job.excluded_worker_ids, @worker.id
    assert_equal({ 'reason' => 'ceiling', 'class' => 'timeout' }, JudgeJobEvent.where(job_id: job.id, event_type: 'swept').last.payload)
    assert_equal :not_processing, JudgePool::Lease.check(job, worker: @worker, token: token) # its heartbeat lists it as lost
  end

  test 'T14: the third attempt past the ceiling is a grading error with the ceiling as its result' do
    job, _ = leased
    job.update_columns(spent_attempts: 2, deadline_at: 1.second.ago)
    assert_equal counts(ceiling: 1, failed: 1), JudgePool::Sweep.run!
    assert job.reload.error?
    assert_equal 'timeout: ceiling passed', job.result
  end

  test 'a job renewed between the scan and the lock is left alone' do
    job, _ = leased
    job.update_columns(lease_expires_at: 1.second.ago)
    Thread.current[:sweep_test_renew] = true
    assert_equal counts, JudgePool::Sweep.run!
    assert job.reload.process?
  ensure
    Thread.current[:sweep_test_renew] = nil
  end

  test 'legacy jobs in process, and an error row that kept its lease columns, are not touched' do
    legacy = Job.create!(job_type: :compile, status: :process, arg: 1, dataset_id: @ds.id, lease_expires_at: 1.hour.ago, deadline_at: 1.hour.ago)
    gone = Job.create!(job_type: :grade, status: :error, arg: @sub.id, dataset_id: @ds.id, lease_expires_at: 1.hour.ago, deadline_at: 1.hour.ago)
    assert_equal counts, JudgePool::Sweep.run!
    assert legacy.reload.process?
    assert gone.reload.error?
  end

  test 'a lease that has not expired at the given time is not swept; the passed time is the one clock' do
    job, _ = leased
    assert_equal counts, JudgePool::Sweep.run!
    assert_equal counts(requeued: 1), JudgePool::Sweep.run!(now: 130.seconds.from_now)
    assert job.reload.wait?
  end

  test 'one failing job is counted and logged and the others are still swept' do
    a, _ = leased
    b, _ = leased(enqueue_poolable(sub: @sub, same_dataset: true))
    [a, b].each { |j| j.update_columns(lease_expires_at: 1.second.ago) }
    real = JudgePool::Attempt.method(:requeue!)
    calls = 0
    JudgePool::Attempt.stub(:requeue!, ->(*args, **kw) { (calls += 1) == 1 ? raise('boom') : real.call(*args, **kw) }) do
      assert_equal counts(requeued: 1, errors: 1), JudgePool::Sweep.run!
    end
    assert_equal 1, [a, b].count { |j| j.reload.wait? }
    assert_equal 1, [a, b].count { |j| j.reload.process? }
  end

  test 'a run handles at most MAX_PER_RUN jobs and reports the rest' do
    jobs = Array.new(3) { |i| Job.create!(job_type: :grade, status: :process, arg: 0, dataset_id: @ds.id, lease_expires_at: 1.hour.ago, shadow: true) }
    stub_const = JudgePool::Sweep::MAX_PER_RUN
    JudgePool::Sweep.send(:remove_const, :MAX_PER_RUN)
    JudgePool::Sweep.const_set(:MAX_PER_RUN, 2)
    begin
      r = JudgePool::Sweep.run!
      assert_equal 1, r[:remaining]
      assert_equal 1, Job.where(id: jobs.map(&:id), status: :process).count
    ensure
      JudgePool::Sweep.send(:remove_const, :MAX_PER_RUN)
      JudgePool::Sweep.const_set(:MAX_PER_RUN, stub_const)
    end
  end
end
