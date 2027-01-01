# Base of the judge API a remote judge worker talks to. It is not the browser
# stack and not the JWT user API: no session, no CSRF, no user. The token travels
# in the Authorization header only (Rails does not log headers).
class Judge::V1::BaseController < ActionController::API
  MAX_CAPABILITIES = 64
  MAX_TEXT = 64
  # The largest request body the judge API reads. The largest correct one is
  # about 1 MB: a progress request of 500 events that are all 1 KB notes, with
  # every character escaped (a complete request is at most about 25 KB: the
  # failure report's fields are cut to 12 KB in all).
  MAX_BODY_BYTES = 2.megabytes
  # Per worker and web process (the store of the claim limit), each a ceiling a
  # correct agent stays far below; see doc/Judge-Worker-Pool.md section 9.
  RATE_STORE = ActiveSupport::Cache::MemoryStore.new

  before_action :require_pool_schema!
  before_action :authenticate_worker!
  before_action :check_protocol!

  private

  # A body over MAX_BODY_BYTES is refused before anything reads it. Not a
  # before_action: the request's parameters (the JSON body) are parsed for the
  # log line before the first callback runs; this runs before that.
  def process_action(*)
    if request.content_length.to_i > MAX_BODY_BYTES
      Rails.logger.warn("[Judge API] #{request.method} #{request.path}: body of #{request.content_length} bytes refused")
      return render(json: { error: 'request body too large', limit_bytes: MAX_BODY_BYTES }, status: :content_too_large)
    end
    super
  end

  # A deployment that has not migrated has no judge_workers table; the
  # timeline table is asked for by name (progress and complete write it).
  def require_pool_schema!
    return if Job.pool_schema? && JudgeJobEvent.table_present?
    render json: { error: 'judge pool is not available on this server' }, status: :service_unavailable
  end

  def too_many_requests
    render json: { error: 'too many requests' }, status: :too_many_requests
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
    v.is_a?(Integer) && v.between?(0, JudgePool::INT_MAX) ? v : nil
  end

  def capabilities_param
    raw = params[:capabilities]
    return [] unless raw.is_a?(Array)
    raw.first(MAX_CAPABILITIES).select { |c| c.is_a?(String) || c.is_a?(Numeric) }.map { |c| c.to_s[0, MAX_TEXT] }
  end
end
