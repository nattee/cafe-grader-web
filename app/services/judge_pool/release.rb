module JudgePool
  # POST /judge/v1/jobs/:id/release (spec 6.2, 7.8 T17): a worker hands a job
  # back unprocessed (drain, policy change). One transaction, job row locked,
  # lease checked under the lock. The attempt is not spent and the worker is
  # not excluded. No worker row is touched.
  class Release
    def initialize(job_id, worker:, token:)
      @job_id = job_id
      @worker = worker
      @token = token
    end

    # 200, or 409 when the lease is not held.
    def call
      Job.transaction do
        job = Job.lock.find_by(id: @job_id, job_type: :grade)
        reason = job ? Lease.check(job, worker: @worker, token: @token) : :no_job
        if reason
          Rails.logger.warn("[JudgePool::Release] job #{@job_id} worker #{@worker&.id}: lease refused (#{reason})")
          next 409
        end
        JudgeJobEvent.append!(job, type: 'released', worker: @worker, payload: { attempt: job.attempts })
        Attempt.requeue!(job, spend: false)
        200
      end
    end
  end
end
