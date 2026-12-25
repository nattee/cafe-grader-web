# A judge agent for tests: posts to /judge/v1 through an integration session
# (an ActionDispatch::IntegrationTest) and returns the parsed body. Task 8
# added #progress; Task 9 added #complete and #release.
class JudgeAgentSim
  attr_reader :last_status

  def initialize(test, worker, token)
    @test = test
    @worker = worker
    @token = token
  end

  # jobs: [{job_id:, lease:}, ...] — the pairs the agent holds.
  def heartbeat(jobs: [], **fields)
    post('/judge/v1/heartbeat', { capabilities: capabilities, jobs: jobs }.merge(fields))
  end

  def claim(max: 1, capabilities: nil, lanes: { compile_idle: 1, run_idle: 1 })
    post('/judge/v1/claim', { max: max, capabilities: capabilities || self.capabilities, lanes: lanes })
  end

  def progress(job_id, lease, events)
    post("/judge/v1/jobs/#{job_id}/progress", { lease: lease, events: events })
  end

  def complete(job_id, lease, **fields)
    post("/judge/v1/jobs/#{job_id}/complete", { lease: lease }.merge(fields))
  end

  def release(job_id, lease)
    post("/judge/v1/jobs/#{job_id}/release", { lease: lease })
  end

  private

  def capabilities = @worker.reload.capabilities || []

  def post(path, body)
    @test.post path, params: body.to_json,
                     headers: { 'Authorization' => "Bearer #{@token}", 'X-Judge-Protocol' => '1',
                                'X-Judge-Agent' => 'sim/0', 'Content-Type' => 'application/json' }
    @last_status = @test.response.status
    JSON.parse(@test.response.body)
  end
end
