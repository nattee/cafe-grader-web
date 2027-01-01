require 'test_helper'

class JudgePoolLeaseTest < ActiveSupport::TestCase
  setup do
    @sub, @ds = poolable_submission
    @w, _ = JudgeWorker.issue!(name: 'lw1', created_by: users(:admin))
    @other, _ = JudgeWorker.issue!(name: 'lw2', created_by: users(:admin))
    env = JudgePool::EnvelopeStore.build(@sub, @ds, priority: 0)
    @job = Job.add_grade_job(@sub, @ds, 0, envelope: env)
    @job.update_columns(status: Job.statuses[:process], judge_worker_id: @w.id, lease_token: 'tok' * 8,
                        lease_expires_at: 2.minutes.from_now, deadline_at: 10.minutes.from_now)
    @sub.update_columns(current_job_id: @job.id)
  end

  def check(job = @job.reload, worker: @w, token: 'tok' * 8) = JudgePool::Lease.check(job, worker: worker, token: token)

  test('a held lease passes') { assert_nil check }
  test('not_processing') { @job.update_columns(status: Job.statuses[:wait]); assert_equal :not_processing, check }
  test('a finished job is not_processing') { @job.update_columns(status: Job.statuses[:success]); assert_equal :not_processing, check }
  test('other_worker') { assert_equal :other_worker, check(worker: @other) }
  test('stale_token') { assert_equal :stale_token, check(token: 'old') }
  test('a nil token is stale') { assert_equal :stale_token, check(token: nil) }
  test('ceiling_passed, however recently the lease was renewed') do
    @job.update_columns(deadline_at: 1.second.ago, lease_expires_at: 2.minutes.from_now)
    assert_equal :ceiling_passed, check
  end
  test('not_current') { @sub.update_columns(current_job_id: @job.id + 1); assert_equal :not_current, check }
  test('a shadow job passes without being the current generation') do
    @sub.update_columns(current_job_id: @job.id + 1)
    @job.update_columns(shadow: true)
    assert_nil check
  end
  test 'the first failing reason wins' do
    @job.update_columns(deadline_at: 1.second.ago)
    @sub.update_columns(current_job_id: nil)
    assert_equal :other_worker, check(worker: @other, token: 'old')
    assert_equal :stale_token, check(token: 'old')
    assert_equal :ceiling_passed, check
  end

  test 'extend! sets the lease 120 s ahead' do
    freeze_time do
      JudgePool::Lease.extend!(@job)
      assert_equal Time.current + 120, @job.reload.lease_expires_at
    end
  end
end
