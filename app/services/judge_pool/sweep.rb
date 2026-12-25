module JudgePool
  # The one-minute sweep (spec 7.5, 7.8 T12-T14): takes back `grade` jobs whose
  # lease expired or whose ceiling passed.
  #
  # Two plain SELECTs (no lock) find candidate ids: status `process`, kind
  # `grade`, and the time condition. Each id then gets its OWN transaction: the
  # job row is locked FOR UPDATE SKIP LOCKED (a row someone holds right now is
  # left for the next minute) and everything is checked again under the lock,
  # because a heartbeat may have renewed the lease in between.
  #
  # ONE clock: the `now` of `run!` serves the queries and the re-check.
  # LOCK ORDER: this writes job rows only; it never touches a worker row.
  module Sweep
    # At most this many jobs per run, in id order; the rest wait for the next
    # minute (`more: true`). Keeps one run short after a long outage.
    MAX_PER_RUN = 500

    SHADOW_WAIT_LIMIT = 1.hour
    SHADOW_BATCH = 100

    # The job work, then the shadow housekeeping (after it, outside any job
    # transaction). The returned counts are the job work's only.
    def self.run!(now: Time.current, limit: MAX_PER_RUN)
      counts = sweep_jobs(now: now, limit: limit)
      shadow_housekeeping(now)
      counts
    end

    # A shadow job no worker took for an hour is over (job `error`, row
    # `failed` with class not_claimed), and graded rows whose diff trigger was
    # missed are diffed. Each part is bounded and rescued.
    def self.shadow_housekeeping(now)
      return unless ShadowGrading.usable?
      begin
        Job.where(status: :wait, job_type: :grade, shadow: true, attempts: 0).where('created_at < ?', now - SHADOW_WAIT_LIMIT)
           .order(:id).limit(SHADOW_BATCH).pluck(:id).each { |id| end_unclaimed_shadow(id, now) }
      rescue StandardError => e
        Rails.logger.warn("[JudgePool::Sweep] unclaimed shadow jobs: #{e.class}: #{e.message.to_s.truncate(200)}")
      end
      begin
        ShadowGrading.catch_up!(now: now)
      rescue StandardError => e
        Rails.logger.warn("[JudgePool::Sweep] shadow catch-up: #{e.class}: #{e.message.to_s.truncate(200)}")
      end
    end

    def self.end_unclaimed_shadow(id, now)
      Job.transaction do
        job = Job.lock('FOR UPDATE SKIP LOCKED').find_by(id: id)
        next unless job && job.wait? && job.shadow? && job.jt_grade? && job.attempts.zero? && job.created_at < now - SHADOW_WAIT_LIMIT
        job.update!(status: :error, result: 'not claimed within 1 hour')
        ShadowGrading.fail_for_job!(job, { 'class' => 'not_claimed', 'result' => job.result })
        JudgeJobEvent.append!(job, type: 'swept', payload: { reason: 'not_claimed' })
      end
    rescue StandardError => e
      Rails.logger.warn("[JudgePool::Sweep] shadow job #{id}: #{e.class}: #{e.message.to_s.truncate(200)}")
    end
    private_class_method :end_unclaimed_shadow

    def self.sweep_jobs(now:, limit:)
      counts = { requeued: 0, failed: 0, converted: 0, ceiling: 0, errors: 0, more: false }
      return counts unless Job.pool_schema? # an unmigrated database: no query names a pool column

      base = Job.where(status: :process, job_type: :grade)
      ids = (base.where('deadline_at < ?', now).order(:id).limit(limit + 1).pluck(:id) +
             base.where('lease_expires_at < ?', now).order(:id).limit(limit + 1).pluck(:id)).uniq.sort
      counts[:more] = ids.size > limit
      return counts if ids.empty?

      settings = JudgeRouting.settings # once per run, for T13
      ids.first(limit).each do |id|
        kinds, ended, fault = sweep_one(id, now, settings)
        next unless kinds
        escalate(fault) if fault
        # ceiling: every job swept for its ceiling; failed: every job that
        # ended in error (either reason); requeued: lease expiries that went
        # back to wait; converted: lease expiries that went to the legacy path.
        kinds.each { |kind| counts[kind] += 1 unless kind == :requeued && ended }
        counts[:failed] += 1 if ended
      rescue StandardError => e
        counts[:errors] += 1
        Rails.logger.warn("[JudgePool::Sweep] job #{id}: #{e.class}: #{e.message.to_s.truncate(200)}")
      end
      counts
    end

    # After the job's transaction has committed (no job lock held): three
    # ceiling faults of one dataset quarantine it. Never changes the sweep.
    def self.escalate(fault)
      Quarantine.escalate!(fault[1], fault[2])
    rescue StandardError => e
      Rails.logger.warn("[JudgePool::Sweep] job #{fault[0]}: escalation failed: #{e.class}: #{e.message.to_s.truncate(200)}")
    end
    private_class_method :escalate

    # [kinds, ended_in_error, fault], kinds a list of :ceiling, :requeued, :converted
    # and fault [job id, dataset id, class] for the escalation after the commit
    # (T14 only); nil when there was nothing to do.
    def self.sweep_one(id, now, settings)
      Job.transaction do
        job = Job.lock('FOR UPDATE SKIP LOCKED').find_by(id: id)
        next nil unless job && job.process? && job.jt_grade?

        worker = job.judge_worker_id && Struct.new(:id).new(job.judge_worker_id)
        if job.deadline_at && job.deadline_at < now # T14, checked first
          ended = Attempt.requeue!(job, spend: true, exclude: job.judge_worker_id, result: 'timeout: ceiling passed') == :error
          JudgeJobEvent.append!(job, type: 'swept', worker: worker, payload: { reason: 'ceiling', class: 'timeout' })
          converted = false
          # the dial: a job back in wait that is no longer routed to the pool goes to the legacy path
          if !ended && !job.shadow? && job.wait? && !routed_to_pool?(job, settings)
            converted = JudgeRouting.convert_to_legacy!(job, locked: true)
            JudgeJobEvent.append!(job, type: 'converted', worker: worker, payload: { reason: 'ceiling' }) if converted
          end
          [converted ? %i[ceiling converted] : %i[ceiling], ended, (job.shadow? ? nil : [job.id, job.dataset_id, 'timeout'])]
        elsif job.lease_expires_at && job.lease_expires_at < now
          if job.shadow? || routed_to_pool?(job, settings) # T12
            ended = Attempt.requeue!(job, spend: true, result: 'lease expired') == :error
            JudgeJobEvent.append!(job, type: 'swept', worker: worker, payload: { reason: 'lease' })
            [%i[requeued], ended]
          else # T13: back to wait without spending, then to the legacy path
            Attempt.requeue!(job, spend: false)
            if JudgeRouting.convert_to_legacy!(job, locked: true)
              JudgeJobEvent.append!(job, type: 'converted', worker: worker, payload: { reason: 'lease' })
              [%i[converted], false]
            else
              [[], false] # back in wait, nothing spent, not converted: counted nowhere
            end
          end
        end
      end
    end

    def self.routed_to_pool?(job, settings)
      submission = Submission.find_by(id: job.arg)
      submission.present? && JudgeRouting.pool?(submission, nil, settings: settings)
    end
    private_class_method :routed_to_pool?
  end
end
