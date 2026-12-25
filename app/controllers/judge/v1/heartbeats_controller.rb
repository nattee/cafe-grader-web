class Judge::V1::HeartbeatsController < Judge::V1::BaseController
  INT_MAX = 2_147_483_647
  MAX_CAPABILITIES = 64
  MAX_TEXT = 64

  def create
    attrs = {
      last_heartbeat: Time.current,
      protocol_version: JudgePool::PROTOCOL,
      agent_version: @agent_version,
      capabilities: capabilities_param,
      runners_total: int_param(:runners_total),
      runners_busy: int_param(:runners_busy),
      disk_free_mb: int_param(:disk_free_mb)
    }
    pause = params[:auto_paused]
    if pause.respond_to?(:key?)
      attrs[:auto_paused_at] = @judge_worker.auto_paused_at || Time.current
      reason = pause[:reason]
      attrs[:auto_pause_reason] = reason.is_a?(String) ? reason.truncate(255) : nil
    else
      attrs[:auto_paused_at] = nil
      attrs[:auto_pause_reason] = nil
    end
    # Hot path: no callbacks (no audit row), no updated_at.
    # Values a worker reports about itself are untrusted text — a view that
    # shows them must escape them.
    @judge_worker.update_columns(attrs)
    render json: @judge_worker.policy(lost: [])
  end

  private

  # A bad value is dropped, never an exception: a worker must be able to keep reporting.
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
