# Base of the judge API a remote judge worker talks to. It is not the browser
# stack and not the JWT user API: no session, no CSRF, no user. The token travels
# in the Authorization header only (Rails does not log headers).
class Judge::V1::BaseController < ActionController::API
  INT_MAX = 2_147_483_647
  MAX_CAPABILITIES = 64
  MAX_TEXT = 64

  before_action :require_pool_schema!
  before_action :authenticate_worker!
  before_action :check_protocol!

  private

  # A deployment that has not migrated has no judge_workers table.
  def require_pool_schema!
    return if Job.pool_schema?
    render json: { error: 'judge pool is not available on this server' }, status: :service_unavailable
  end

  def authenticate_worker!
    token = request.authorization.to_s[/\ABearer\s+(\S+)\z/i, 1]
    @judge_worker = JudgeWorker.authenticate(token)
    if @judge_worker.nil?
      render json: { error: 'unknown or revoked token' }, status: :unauthorized
      return
    end
    Current.actor_note = "judge worker #{@judge_worker.name}"
  end

  def check_protocol!
    @agent_version = request.headers['X-Judge-Agent'].to_s.truncate(255).presence
    return if request.headers['X-Judge-Protocol'].to_s == JudgePool::PROTOCOL.to_s
    render json: { error: 'unsupported protocol version', supported: { min: JudgePool::PROTOCOL, max: JudgePool::PROTOCOL } },
           status: :upgrade_required
  end

  # What a worker says about itself is untrusted: a bad value is dropped or
  # clamped, never an exception, so a worker can keep reporting.
  def int_param(key)
    v = params[key]
    v = v.to_i if v.is_a?(String) && v.match?(/\A\d{1,9}\z/)
    v.is_a?(Integer) && v.between?(0, INT_MAX) ? v : nil
  end

  def capabilities_param
    raw = params[:capabilities]
    return [] unless raw.is_a?(Array)
    raw.first(MAX_CAPABILITIES).select { |c| c.is_a?(String) || c.is_a?(Numeric) }.map { |c| c.to_s[0, MAX_TEXT] }
  end
end
