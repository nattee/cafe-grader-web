module JudgePool
  # The lease check of spec 6.2 rule 2. Call it on a row the caller has
  # locked, inside the transaction that will change the job.
  module Lease
    # nil when the lease holds, else the first failing reason.
    def self.check(job, worker:, token:)
      return :not_processing unless job.process?
      return :other_worker unless worker && job.judge_worker_id == worker.id
      return :stale_token unless job.lease_token.present? && token.is_a?(String) &&
                                 ActiveSupport::SecurityUtils.secure_compare(job.lease_token, token)
      return :ceiling_passed if job.deadline_at && job.deadline_at < Time.current
      return :not_current if !job.shadow? && Submission.where(id: job.arg).pick(:current_job_id) != job.id
      nil
    end

    def self.extend!(job)
      job.update_columns(lease_expires_at: Time.current + LEASE_SECONDS)
    end
  end
end
