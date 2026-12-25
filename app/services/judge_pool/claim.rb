module JudgePool
  # The two-step claim of spec 6.2.
  #
  # Step 1 is one plain SELECT of ids (no lock, so it may scan as many rows as
  # it needs) with every filter in SQL. Step 2 locks one candidate at a time by
  # primary key with SKIP LOCKED, re-checks it, and takes it (T3), one
  # transaction per job.
  class Claim
    MAX_PER_CLAIM = 16

    def initialize(worker, max:, capabilities:)
      @worker = worker
      @max = max
      @capabilities = Array(capabilities).map(&:to_s)
    end

    def call
      n = allowed_count
      return [] if n <= 0
      jobs = []
      candidate_ids(n).each do |id|
        break if jobs.size >= n
        job = take(id)
        jobs << job if job
      end
      jobs
    end

    # Step 1: the candidate ids, one non-locking SELECT, `LIMIT 2 x n`.
    def candidate_ids(n)
      candidates_relation(2 * n).pluck(:id)
    end

    # Step 2 for one id; nil when the row is gone, locked by someone else, no
    # longer waiting, or no longer allowed. One transaction, one row locked.
    def take(id)
      Job.transaction do
        j = Job.lock('FOR UPDATE SKIP LOCKED').where(id: id, status: :wait, job_type: :grade).first
        next nil unless j && still_allowed?(j)
        j.update!(status: :process, attempts: j.attempts + 1, lease_token: SecureRandom.hex(16),
                  lease_expires_at: Time.current + LEASE_SECONDS,
                  deadline_at: Time.current + Ceiling.claim_s(j.envelope),
                  judge_worker_id: @worker.id)
        j
      end
    end

    # Step 1. A relation so a test can look at its SQL.
    def candidates_relation(limit)
      now = Time.current
      Job.where(status: :wait, job_type: :grade)
         .where('jobs.requires IS NULL OR JSON_CONTAINS(CAST(? AS JSON), jobs.requires)', @capabilities.to_json)
         .where('NOT EXISTS (SELECT 1 FROM datasets WHERE datasets.id = jobs.dataset_id AND datasets.judge_quarantined_at IS NOT NULL)')
         .where('jobs.excluded_worker_ids IS NULL OR NOT JSON_CONTAINS(jobs.excluded_worker_ids, CAST(? AS JSON)) OR jobs.updated_at < ?',
                @worker.id.to_s, now - EXCLUSION_SECONDS)
         .order(priority: :desc, id: :asc)
         .limit(limit)
         .select(:id)
    end

    private

    # `max` cut by pause, allowed kinds, max_concurrency and the cap of 16.
    def allowed_count
      n = [[@max.to_i, 0].max, MAX_PER_CLAIM].min
      return 0 if @worker.paused_any? || !@worker.kinds.include?('grade')
      if @worker.max_concurrency
        held = Job.where(judge_worker_id: @worker.id, status: :process, job_type: :grade).count
        n = [n, @worker.max_concurrency - held].min
      end
      [n, 0].max
    end

    # The guards of T3 that step 1 checked in SQL, checked again on the row
    # that is now locked: a quarantine or an exclusion may have landed between.
    def still_allowed?(job)
      excluded = Array(job.excluded_worker_ids).include?(@worker.id) && job.updated_at >= Time.current - EXCLUSION_SECONDS
      return false if excluded
      !Dataset.where(id: job.dataset_id).where.not(judge_quarantined_at: nil).exists?
    end
  end
end
