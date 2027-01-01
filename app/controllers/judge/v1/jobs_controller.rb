class Judge::V1::JobsController < Judge::V1::BaseController
  # A correct agent flushes a job's events at most every 500 ms or 20 events,
  # and posts one complete per job: these hold a host of about 100 jobs at once.
  PROGRESS_PER_SECOND = 200
  COMPLETE_PER_SECOND = 100

  before_action :find_grade_job
  rate_limit to: PROGRESS_PER_SECOND, within: 1.second, by: -> { @judge_worker.id }, store: RATE_STORE, name: 'progress',
             with: -> { too_many_requests }, only: :progress
  rate_limit to: COMPLETE_PER_SECOND, within: 1.second, by: -> { @judge_worker.id }, store: RATE_STORE, name: 'complete',
             with: -> { too_many_requests }, only: :complete

  # Body: {lease, events: [...]}. 200 {ok: true}; 409 {error: "lost"}; 422 (a
  # malformed body, or more events than the attempt may have); 503 as for
  # complete.
  def progress
    events = params[:events]
    events = events.map { |e| e.respond_to?(:to_unsafe_h) ? e.to_unsafe_h : e } if events.is_a?(Array)
    lease = params[:lease]
    outcome = JudgePool::Progress.new(@job_id, worker: @judge_worker, token: lease.is_a?(String) ? lease : nil, events: events).call
    if outcome == :ok
      render json: { ok: true }
    else
      render json: { error: 'lost' }, status: :conflict
    end
  rescue JudgePool::Invalid => e
    render json: { error: e.message, details: e.details }, status: :unprocessable_content
  rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout
    busy
  end

  # Body: {lease, outcome, max_runtime_ms, peak_memory_kb, failure?}.
  # 200 {ok: true, ...}; 409 {error: "lost"}; 422 (a malformed body, or
  # {error: "results missing", missing: [...]}); 503 + Retry-After when the
  # database deadlocked or timed out on the row lock (nothing was written; the
  # agent sends the same request again).
  def complete
    body = params.to_unsafe_h.slice('outcome', 'max_runtime_ms', 'peak_memory_kb', 'failure')
    body['max_runtime_ms'] = int_param(:max_runtime_ms)
    body['peak_memory_kb'] = int_param(:peak_memory_kb)
    result = JudgePool::Complete.new(@job_id, worker: @judge_worker, token: lease_param, body: body).call
    render json: result.body, status: result.status
  rescue JudgePool::Invalid => e
    render json: { error: e.message, details: e.details }, status: :unprocessable_content
  rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout
    busy
  end

  # Body: {lease}. 200 {ok: true}; 409 {error: "lost"}; 503 as for complete.
  def release
    status = JudgePool::Release.new(@job_id, worker: @judge_worker, token: lease_param).call
    render json: (status == 200 ? { ok: true } : { error: 'lost' }), status: status
  rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout
    busy
  end

  private

  def lease_param
    params[:lease].is_a?(String) ? params[:lease] : nil
  end

  def busy
    response.headers['Retry-After'] = '1'
    render json: { error: 'busy, try again' }, status: :service_unavailable
  end

  def find_grade_job
    @job_id = params[:id].to_s.match?(/\A\d{1,18}\z/) ? params[:id].to_i : nil
    return if @job_id && Job.where(id: @job_id, job_type: :grade).exists?
    render json: { error: 'no such job' }, status: :not_found
  end
end
