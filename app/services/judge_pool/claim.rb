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
      @stopped = false
      candidate_ids(n).each do |id|
        break if jobs.size >= n || @stopped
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
    # longer waiting, or no longer allowed. One transaction per job.
    #
    # LOCK ORDER: worker row first, then job row. Any transaction that locks
    # both must take them in this order (Task 9's must not lock a job and then
    # wait for its worker). The worker row is locked so two claims by one worker
    # serialise and the policy (revoked, paused, kinds, max_concurrency) is read
    # on the row as it is now (T3 guards). A failed policy check sets @stopped:
    # #call stops its loop.
    def take(id)
      Job.transaction do
        w = JudgeWorker.lock.find_by(id: @worker.id)
        unless w && policy_allows?(w)
          @stopped = true
          next nil
        end
        j = Job.lock('FOR UPDATE SKIP LOCKED').where(id: id, status: :wait, job_type: :grade).first
        next nil unless j && still_allowed?(j)
        now = Time.current
        j.update!(status: :process, attempts: j.attempts + 1, lease_token: SecureRandom.hex(16),
                  lease_expires_at: now + LEASE_SECONDS,
                  deadline_at: now + Ceiling.claim_s(j.envelope),
                  judge_worker_id: w.id)
        # the timeline row is part of the claim: one transaction, job row locked
        JudgeJobEvent.append!(j, type: 'claimed', worker: w, payload: { attempt: j.attempts }, at: now) if JudgeJobEvent.table_present?
        j
      end
    rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout => e
      # the job row is taken SKIP LOCKED, so a lock wait that timed out was on
      # the worker row: every further take would wait as long again
      @stopped = true if e.is_a?(ActiveRecord::LockWaitTimeout)
      Rails.logger.warn("[JudgePool::Claim] worker #{@worker.id} skipped job #{id}: #{e.class}")
      nil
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

    # The worker-side guards of T3, on the locked worker row.
    # Mirrored by JudgeWorker#can_take_grade_jobs? (used by JudgeRouting.unclaimable):
    # keep the revoked / paused / kinds checks of the two in step.
    def policy_allows?(w)
      return false if w.revoked? || w.paused_any? || !w.kinds.include?('grade')
      return true unless w.max_concurrency
      Job.where(judge_worker_id: w.id, status: :process, job_type: :grade).count < w.max_concurrency
    end

    # The guards of T3 that step 1 checked in SQL, checked again on the row
    # that is now locked: a quarantine or an exclusion may have landed between.
    def still_allowed?(job)
      return false if !job.shadow? && Submission.where(id: job.arg).pick(:current_job_id) != job.id
      excluded = Array(job.excluded_worker_ids).include?(@worker.id) && job.updated_at >= Time.current - EXCLUSION_SECONDS
      return false if excluded
      !Dataset.where(id: job.dataset_id).where.not(judge_quarantined_at: nil).exists?
    end
  end
end
