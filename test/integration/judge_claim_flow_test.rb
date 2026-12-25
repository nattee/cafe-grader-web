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

  test 'the job is not handed out twice, and the second claim is told to wait' do
    @agent.claim(max: 1, capabilities: @job.requires)
    body = @agent.claim(max: 1, capabilities: @job.requires)
    assert_equal [], body['jobs']
    assert_equal 200, body['retry_after_ms']
  end
end
