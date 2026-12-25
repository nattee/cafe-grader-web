module JudgeApiHelpers
  def judge_worker_with_token(name = 'w1')
    admin = User.first
    JudgeWorker.issue!(name: name, created_by: admin)
  end

  def judge_headers(token)
    { 'Authorization' => "Bearer #{token}", 'X-Judge-Protocol' => '1', 'X-Judge-Agent' => 'spec/0' }
  end
end

RSpec.configure do |config|
  config.include JudgeApiHelpers, type: :request
end
