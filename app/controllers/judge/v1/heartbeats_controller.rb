class Judge::V1::HeartbeatsController < Judge::V1::BaseController
  def create
    attrs = {
      last_heartbeat: Time.current,
      protocol_version: JudgePool::PROTOCOL,
      agent_version: @agent_version,
      capabilities: Array(params[:capabilities]).map(&:to_s),
      runners_total: int_param(:runners_total),
      runners_busy: int_param(:runners_busy),
      disk_free_mb: int_param(:disk_free_mb)
    }
    pause = params[:auto_paused]
    if pause.respond_to?(:key?)
      attrs[:auto_paused_at] = @judge_worker.auto_paused_at || Time.current
      attrs[:auto_pause_reason] = pause[:reason].to_s.truncate(255)
    else
      attrs[:auto_paused_at] = nil
      attrs[:auto_pause_reason] = nil
    end
    # hot path: no callbacks (no audit row), no updated_at
    @judge_worker.update_columns(attrs)
    render json: @judge_worker.policy(lost: [])
  end

  private

  def int_param(key)
    Integer(params[key].to_s, exception: false)
  end
end
