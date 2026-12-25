class Judge::V1::HeartbeatsController < Judge::V1::BaseController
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
    render json: @judge_worker.policy(lost: renew_leases)
  end

  private

  MAX_PAIRS = 256

  # The reported {job_id, lease} pairs. Each is checked in its own transaction
  # with the job row locked (spec 6.2 rule 1); a pair that passes renews the
  # lease, any other is `lost`. A job id that is not an integer cannot be
  # listed and is dropped; an unknown id is lost.
  def renew_leases
    raw = params[:jobs]
    return [] unless raw.is_a?(Array)
    lost = []
    raw.first(MAX_PAIRS).each do |pair|
      next unless pair.is_a?(ActionController::Parameters)
      id = pair[:job_id]
      id = id.to_i if id.is_a?(String) && id.match?(/\A\d{1,18}\z/)
      next unless id.is_a?(Integer) && id.positive?
      token = pair[:lease]
      Job.transaction do
        job = Job.lock.find_by(id: id, job_type: :grade)
        if job && JudgePool::Lease.check(job, worker: @judge_worker, token: token.is_a?(String) ? token : nil).nil?
          JudgePool::Lease.extend!(job)
        else
          lost << id
        end
      end
    end
    lost.uniq
  end
end
