class Judge::V1::ClaimsController < Judge::V1::BaseController
  # Per web process (production has no shared cache store); the limit only has
  # to stop an agent in a tight loop. Its own store, not Rails.cache.
  RATE_STORE = ActiveSupport::Cache::MemoryStore.new
  RETRY_AFTER_MS = JudgeWorker::POLL_MS

  rate_limit to: 20, within: 1.second, by: -> { @judge_worker.id }, store: RATE_STORE,
             with: -> { render json: { error: 'too many claims' }, status: :too_many_requests }

  # Body: {max, capabilities, lanes}. `lanes` is accepted and not used. A
  # missing or bad `max` (negative, not a number, above the integer range) is dropped: 0 jobs; one above 16 is cut to 16 by the claim.
  def create
    jobs = JudgePool::Claim.new(@judge_worker, max: int_param(:max) || 0, capabilities: capabilities_param).call
    base_url = request.base_url + request.script_name
    envelopes = jobs.map { |j| j.envelope_for_claim(base_url: base_url, server_name: request.host) }
    render json: { jobs: envelopes, retry_after_ms: envelopes.empty? ? RETRY_AFTER_MS : 0 }
  end
end
