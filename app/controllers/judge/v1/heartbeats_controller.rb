class Judge::V1::HeartbeatsController < Judge::V1::BaseController
  # A correct agent beats every 5 seconds (0.2 a second).
  RATE_PER_SECOND = 5

  rate_limit to: RATE_PER_SECOND, within: 1.second, by: -> { @judge_worker.id }, store: RATE_STORE, name: 'heartbeat',
             with: -> { too_many_requests }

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

  # Pairs beyond the 256th are ignored (neither renewed nor lost).
  MAX_PAIRS = 256

  # The reported {job_id, lease} pairs. Each is checked in its own transaction
  # with the job row locked SKIP LOCKED (spec 6.2 rule 1); a pair that passes
  # renews the lease, any other is `lost`. A job id that is not an integer
  # cannot be listed and is dropped; an id with no row is lost. A row that
  # exists but is locked by someone else right now is left out of both lists:
  # the next beat settles it. An id renewed by one of its pairs is never lost
  # (an old attempt's pair beside the current one).
  def renew_leases
    raw = params[:jobs]
    return [] unless raw.is_a?(Array)
    lost = []
    renewed = []
    raw.first(MAX_PAIRS).each do |pair|
      next unless pair.is_a?(ActionController::Parameters)
      id = pair[:job_id]
      id = id.to_i if id.is_a?(String) && id.match?(/\A\d{1,18}\z/)
      next unless id.is_a?(Integer) && id.positive?
      token = pair[:lease]
      token = nil unless token.is_a?(String)
      case renew_pair(id, token)
      when :renewed then renewed << id
      when :lost then lost << id
      end
    end
    (lost - renewed).uniq
  end

  # What Lease.check and Lease.extend! read: the row without its envelope.
  LEASE_COLUMNS = %i[id job_type status judge_worker_id lease_token lease_expires_at deadline_at shadow arg].freeze

  # :renewed, :lost or :busy (locked right now; says nothing).
  def renew_pair(id, token)
    Job.transaction do
      job = Job.lock('FOR UPDATE SKIP LOCKED').select(LEASE_COLUMNS).find_by(id: id, job_type: :grade)
      if job.nil?
        next(Job.where(id: id, job_type: :grade).exists? ? :busy : :lost)
      end
      if JudgePool::Lease.check(job, worker: @judge_worker, token: token).nil?
        JudgePool::Lease.extend!(job)
        :renewed
      else
        :lost
      end
    end
  rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout => e
    Rails.logger.warn("[Judge heartbeat] worker #{@judge_worker.id} job #{id}: #{e.class}")
    :busy
  end
end
