require 'test_helper'

# A claim and the heartbeats that keep it, end to end through the HTTP API.
class JudgeClaimFlowTest < ActionDispatch::IntegrationTest
  setup do
    @sub, @ds = poolable_submission
    @worker, token = JudgeWorker.issue!(name: 'flow1', created_by: users(:admin))
    @worker.update_columns(capabilities: %w[lang:cpp])
    @agent = JudgeAgentSim.new(self, @worker, token)
    env = JudgePool::EnvelopeStore.build(@sub, @ds, priority: 0)
    @job = Job.add_grade_job(@sub, @ds, 0, envelope: env)
    @sub.update_columns(current_job_id: @job.id)
  end

  test 'claim, then heartbeats renew the lease by (job, token) pair' do
    body = @agent.claim(max: 1, capabilities: [@job.requires].flatten)
    assert_equal 200, @agent.last_status
    env = body['jobs'].first
    assert_equal @job.id, env['job']['id']
    assert_equal 1, env['job']['attempt']
    token = env['job']['lease']['token']
    assert_equal 0, body['retry_after_ms']

    travel 60.seconds do
      beat = @agent.heartbeat(jobs: [{ job_id: @job.id, lease: token }])
      assert_equal [], beat['lost']
      assert_in_delta 120, @job.reload.lease_expires_at - Time.current, 2
    end

    # an older attempt's token, another id, a job id nobody has
    beat = @agent.heartbeat(jobs: [{ job_id: @job.id, lease: 'old' }, { job_id: @job.id + 100_000, lease: token }])
    assert_equal [@job.id, @job.id + 100_000], beat['lost']
  end

  test 'a heartbeat renews a lease without loading the job envelope' do
    token = @agent.claim(max: 1, capabilities: [@job.requires].flatten)['jobs'].first['job']['lease']['token']
    locks = []
    cb = ->(*, payload) { locks << payload[:sql] if payload[:sql].include?('FOR UPDATE SKIP LOCKED') }
    ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') do
      assert_equal [], @agent.heartbeat(jobs: [{ job_id: @job.id, lease: token }])['lost']
    end
    assert_equal 1, locks.size
    refute_match(/envelope|`jobs`\.\*/, locks.first)
  end

  test 'without the timeline table the judge API is not available (503), whatever the pool columns say' do
    JudgeJobEvent.stub(:table_present?, false) do
      @agent.heartbeat
      assert_equal 503, @agent.last_status
    end
    @agent.heartbeat
    assert_equal 200, @agent.last_status
  end

  test 'a deadlock in progress is answered 503 with Retry-After, as complete and release are' do
    token = @agent.claim(max: 1, capabilities: [@job.requires].flatten)['jobs'].first['job']['lease']['token']
    deadlocking = Object.new
    def deadlocking.call = raise(ActiveRecord::Deadlocked, 'Deadlock found when trying to get lock')
    JudgePool::Progress.stub(:new, ->(*_a, **_k) { deadlocking }) do
      @agent.progress(@job.id, token, [{ seq: 1, type: 'note', text: 'x' }])
    end
    assert_equal 503, @agent.last_status
    assert_equal '1', response.headers['Retry-After']
  end

  test 'a body over 2 MB is refused before it is read, with no other effect' do
    assert_no_changes -> { @worker.reload.last_heartbeat } do
      @agent.heartbeat(capabilities: ['x' * (Judge::V1::BaseController::MAX_BODY_BYTES + 1)])
    end
    assert_equal 413, @agent.last_status
  end

  test 'a heartbeat pair of the attempt before a Retry is lost and renews nothing' do
    token = @agent.claim(max: 1, capabilities: [@job.requires].flatten)['jobs'].first['job']['lease']['token']
    # the attempt ends in error (its third try), then an admin presses Retry
    @job.reload.update_columns(status: Job.statuses[:error], spent_attempts: 3)
    @sub.update_columns(status: Submission.statuses[:grader_error])
    assert @job.retry_from_error!
    before = @job.reload.lease_expires_at
    beat = @agent.heartbeat(jobs: [{ job_id: @job.id, lease: token }])
    assert_equal [@job.id], beat['lost']
    @job.reload
    assert @job.wait?
    assert_equal before, @job.lease_expires_at
    assert_nil @job.lease_token
  end

  test 'the job is not handed out twice, and the second claim is told to wait' do
    @agent.claim(max: 1, capabilities: @job.requires)
    body = @agent.claim(max: 1, capabilities: @job.requires)
    assert_equal [], body['jobs']
    assert_equal 200, body['retry_after_ms']
  end
end
