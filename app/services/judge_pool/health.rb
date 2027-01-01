module JudgePool
  # The health line of the Graders page (spec 7.9): red lines (and one amber
  # line, for quarantined datasets), each only when its condition holds, or one
  # :ok line. The page calls this on every load, so
  # the cost is a handful of queries that does not grow with the number of
  # workers, and no query reads a job's envelope.
  module Health
    Line = Data.define(:level, :key, :text, :detail)

    SWEEP_STALE_AFTER = 5.minutes
    RECLAIM_STALE_AFTER = 30.minutes
    OK_TEXT = 'Judge pool: nothing needs attention'.freeze
    # a worker row without its token digests: nothing here needs them. A method,
    # not a constant: loading this file must not touch a table that may not exist.
    def self.worker_columns
      JudgeWorker.column_names - %w[token_digest previous_token_digest previous_valid_until]
    end

    # The page shows the pool only on a database that has been migrated.
    def self.available?
      Job.pool_schema? && JudgeJobEvent.table_present? && JudgeWorker.table_exists? &&
        Dataset.column_names.include?('judge_quarantined_at')
    end

    # Every worker, newest columns only, in name order.
    def self.workers
      JudgeWorker.select(worker_columns).order(:name).includes(:created_by).to_a
    end

    # { worker id => [job ids in `process`] }: ONE query for all workers.
    def self.process_jobs_by_worker(worker_ids)
      return {} if worker_ids.empty?
      Job.where(status: :process, job_type: :grade, judge_worker_id: worker_ids).order(:id)
         .pluck(:judge_worker_id, :id).group_by(&:first).transform_values { |rows| rows.map(&:last) }
    end

    # { worker id => [login or nil, Time] } for workers paused by hand: who, from
    # the audit rows `audited` wrote on the update that set `paused`.
    # Two queries, whatever the number of workers.
    def self.paused_by(worker_ids)
      return {} if worker_ids.empty?
      rows = AuditLog.where(auditable_type: 'JudgeWorker', auditable_id: worker_ids, action: 'update')
                     .where("JSON_CONTAINS_PATH(object_changes, 'one', '$.paused')")
                     .order(id: :desc).limit(200).pluck(:auditable_id, :user_id, :object_changes, :created_at)
      newest = {}
      rows.each do |wid, uid, changes, at|
        next if newest.key?(wid)
        newest[wid] = [uid, at] if Array(changes['paused']).last == true
      end
      logins = User.where(id: newest.values.filter_map(&:first)).pluck(:id, :login).to_h
      newest.transform_values { |uid, at| [logins[uid], at] }
    end

    # Everything the Judge Workers card shows, in a fixed number of queries.
    Card = Data.define(:workers, :jobs, :paused_by)

    def self.card
      workers = self.workers
      Card.new(workers: workers,
               jobs: process_jobs_by_worker(workers.map(&:id)),
               paused_by: paused_by(workers.select(&:paused).map(&:id)))
    end

    # `workers` may be passed by a caller that has loaded them already.
    def self.lines(now: Time.current, workers: nil)
      workers ||= JudgeWorker.select(worker_columns).to_a
      by_state = Job.where(job_type: :grade, status: %i[wait process]).group(:status).count
      waiting = by_state['wait'].to_i
      live = workers.select { |w| !w.revoked? && w.live?(now) }
      red = []

      sweep = JudgeTaskRun.last_run('judge_lease_sweep')
      if (by_state.values.sum > 0 || workers.any? { |w| !w.revoked? }) && (sweep.nil? || sweep < now - SWEEP_STALE_AFTER)
        red << line(:sweep, "The lease sweep last ran #{ago(sweep, now)}. Is a Solid Queue worker running on this host?")
      end

      # Red only when a RECORDED run is over 30 minutes old. A run never recorded
      # is not red in any environment (a host with no Solid Queue worker has none).
      reclaim = JudgeTaskRun.last_run('grader_job_reclaim')
      if reclaim && reclaim < now - RECLAIM_STALE_AFTER
        red << line(:reclaim, "The legacy job reclaim last ran #{ago(reclaim, now)}.")
      end

      if waiting > 0 && live.empty?
        red << line(:no_worker, "#{waiting} grade #{'job'.pluralize(waiting)} #{waiting == 1 ? 'is' : 'are'} waiting and no judge worker is connected.", waiting)
      end

      JudgeRouting.unclaimable(now: now).each do |group|
        need = group[:requires].empty? ? 'a worker' : group[:requires].join(', ')
        red << line(:unclaimable, "#{group[:count]} #{'job'.pluralize(group[:count])} #{group[:count] == 1 ? 'needs' : 'need'} #{need} and no connected worker has it.", group)
      end

      live.each do |w|
        failure = w.last_failure
        next unless failure.is_a?(Hash) && failure['class'] == 'net_gate_missing'
        next if Array(w.capabilities).map(&:to_s).include?('net')
        red << line(:net_gate, "#{w.name} lost its network gate.", w.id)
      end

      held = Dataset.where.not(judge_quarantined_at: nil).count
      # amber, not red: the Held Out of the Pool card below lists each one with Release
      red << line(:quarantine, "#{held} #{'dataset'.pluralize(held)} #{held == 1 ? 'is' : 'are'} held out of the pool.", held, level: :amber) if held > 0

      red.empty? ? [Line.new(level: :ok, key: :ok, text: OK_TEXT, detail: nil)] : red
    end

    def self.line(key, text, detail = nil, level: :red)
      Line.new(level: level, key: key, text: text, detail: detail)
    end
    private_class_method :line

    # "never", "42 s ago", "6 min ago", "3 h ago", "2 d ago"
    def self.ago(time, now = Time.current)
      return 'never' if time.nil?
      s = [(now - time).to_i, 0].max
      return "#{s} s ago" if s < 60
      return "#{s / 60} min ago" if s < 3600
      return "#{s / 3600} h ago" if s < 86_400
      "#{s / 86_400} d ago"
    end
  end
end
