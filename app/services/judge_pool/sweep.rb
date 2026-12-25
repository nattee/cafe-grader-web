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
    # minute (`remaining:`). Keeps one run short after a long outage.
    MAX_PER_RUN = 500

    def self.run!(now: Time.current)
      counts = { requeued: 0, failed: 0, converted: 0, ceiling: 0, errors: 0, remaining: 0 }
      base = Job.where(status: :process, job_type: :grade)
      ids = (base.where('deadline_at < ?', now).order(:id).limit(MAX_PER_RUN + 1).pluck(:id) +
             base.where('lease_expires_at < ?', now).order(:id).limit(MAX_PER_RUN + 1).pluck(:id)).uniq.sort
      counts[:remaining] = [ids.size - MAX_PER_RUN, 0].max
      return counts if ids.empty?

      settings = JudgeRouting.settings # once per run, for T13
      ids.first(MAX_PER_RUN).each do |id|
        kind, ended = sweep_one(id, now, settings)
        next unless kind
        # ceiling: every job swept for its ceiling; failed: every job that
        # ended in error (either reason); requeued: lease expiries that went
        # back to wait; converted: lease expiries that went to the legacy path.
        counts[kind] += 1 unless kind == :requeued && ended
        counts[:failed] += 1 if ended
      rescue StandardError => e
        counts[:errors] += 1
        Rails.logger.warn("[JudgePool::Sweep] job #{id}: #{e.class}: #{e.message.to_s.truncate(200)}")
      end
      counts
    end

    # [kind, ended_in_error] with kind :ceiling, :requeued or :converted; nil
    # when there was nothing to do.
    def self.sweep_one(id, now, settings)
      Job.transaction do
        job = Job.lock('FOR UPDATE SKIP LOCKED').find_by(id: id)
        next nil unless job && job.process? && job.jt_grade?

        worker = job.judge_worker_id && Struct.new(:id).new(job.judge_worker_id)
        if job.deadline_at && job.deadline_at < now # T14, checked first
          ended = Attempt.requeue!(job, spend: true, exclude: job.judge_worker_id, result: 'timeout: ceiling passed') == :error
          JudgeJobEvent.append!(job, type: 'swept', worker: worker, payload: { reason: 'ceiling', class: 'timeout' })
          [:ceiling, ended]
        elsif job.lease_expires_at && job.lease_expires_at < now
          if job.shadow? || routed_to_pool?(job, settings) # T12
            ended = Attempt.requeue!(job, spend: true, result: 'lease expired') == :error
            JudgeJobEvent.append!(job, type: 'swept', worker: worker, payload: { reason: 'lease' })
            [:requeued, ended]
          else # T13: back to wait without spending, then to the legacy path
            Attempt.requeue!(job, spend: false)
            JudgeRouting.convert_to_legacy!(job, locked: true)
            JudgeJobEvent.append!(job, type: 'converted', worker: worker, payload: { reason: 'lease' })
            [:converted, false]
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
