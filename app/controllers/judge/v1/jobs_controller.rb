class Judge::V1::JobsController < Judge::V1::BaseController
  before_action :find_grade_job

  # Body: {lease, events: [...]}. 200 {ok: true}; 409 {error: "lost"}; 422.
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
  end

  private

  def find_grade_job
    @job_id = params[:id].to_s.match?(/\A\d{1,18}\z/) ? params[:id].to_i : nil
    return if @job_id && Job.where(id: @job_id, job_type: :grade).exists?
    render json: { error: 'no such job' }, status: :not_found
  end
end
