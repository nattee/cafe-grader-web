module JudgePool
  # POST /judge/v1/jobs/:id/progress (spec 6.2 rules 1-4, 6.5, 7.8 T4/T5).
  #
  # ONE transaction with the JOB row locked (a blocking FOR UPDATE: a progress
  # request must not be dropped). The worker row is never locked or written in
  # here (lock order: worker, then job). The lease is checked under the lock
  # before anything is written; a refused or invalid request writes nothing.
  class Progress
    MAX_EVENTS = 500
    NOTE_BYTES = 1_024
    RESULT_TEXT_LIMIT = 250    # as the column's legacy cut (spec 6.5)
    ISOLATE_MESSAGE_LIMIT = 255 # string column length; the legacy path writes it unbounded (it is isolate's own text)
    COMPILER_MESSAGE_LIMIT = ActiveRecordSink::COMPILER_MESSAGE_LIMIT
    SHORT_TEXT = 64
    TYPES = %w[claimed compiled run_started testcase note].freeze
    RESULTS = (Evaluation.results.keys - ['waiting']).freeze
    # Events one attempt may store: testcases x 3 + 100 (a correct agent sends
    # about one per testcase and a handful more).
    EVENTS_PER_TESTCASE = 3
    EVENTS_EXTRA = 100
    # Numeric fields an agent may add; kept on the timeline only.
    EXTRA_INTS = %w[elapsed_ms cpu_ms wall_ms].freeze

    def initialize(job_id, worker:, token:, events:)
      @job_id = job_id
      @worker = worker
      @token = token
      @events = events
    end

    # :ok or :lost; raises Invalid.
    def call
      events = normalize(@events)
      Job.transaction do
        job = Job.lock.find_by(id: @job_id, job_type: :grade)
        reason = job ? Lease.check(job, worker: @worker, token: @token) : :no_job
        if reason
          Rails.logger.warn("[JudgePool::Progress] job #{@job_id} worker #{@worker&.id}: lease refused (#{reason})")
          next :lost
        end
        check_snapshot!(job, events)
        check_event_cap!(job, events)
        writer = JudgePool.writer_for(job)
        events.each { |ev| apply(job, writer, ev) }
        Lease.extend!(job)
        :ok
      end
    end

    private

    # Structural checks and bounds, before any database access. Returns a
    # clean list of {seq, type, at, payload}.
    def normalize(raw)
      raise Invalid.new('events must be an array of 1 to 500 objects', ['events']) unless raw.is_a?(Array) && raw.size.between?(1, MAX_EVENTS)
      problems = []
      list = raw.each_with_index.map do |ev, i|
        unless ev.is_a?(Hash)
          problems << "events[#{i}] is not an object"
          next
        end
        clean_event(ev.with_indifferent_access, i, problems)
      end
      raise Invalid.new('invalid events', problems) if problems.any?
      list.compact
    end

    def clean_event(ev, i, problems)
      seq = ev['seq']
      problems << "events[#{i}].seq must be a positive integer" unless seq.is_a?(Integer) && seq.between?(1, INT_MAX)
      type = ev['type']
      unless type.is_a?(String) && TYPES.include?(type)
        problems << "events[#{i}].type is unknown"
        return nil
      end
      payload = {}
      case type
      when 'claimed'
        %w[lane runner].each { |k| payload[k] = ev[k].to_s[0, SHORT_TEXT] if ev[k].is_a?(String) || ev[k].is_a?(Numeric) }
      when 'compiled'
        problems << "events[#{i}].ok must be a boolean" unless [true, false].include?(ev['ok'])
        problems << "events[#{i}].compiler_message must be a string" unless ev['compiler_message'].is_a?(String)
        payload['ok'] = ev['ok']
        payload['compiler_message'] = ev['compiler_message'].to_s[0, COMPILER_MESSAGE_LIMIT]
        payload['elapsed_ms'] = ev['elapsed_ms'] if int?(ev['elapsed_ms'])
      when 'run_started'
        payload['runners'] = ev['runners'] if int?(ev['runners'])
      when 'testcase'
        payload.merge!(testcase_payload(ev, i, problems))
      when 'note'
        problems << "events[#{i}].text must be a string" unless ev['text'].is_a?(String)
        payload['text'] = ev['text'].to_s.byteslice(0, NOTE_BYTES).scrub('')
      end
      { seq: seq, type: type, at: parse_at(ev['at']), payload: payload }
    end

    def testcase_payload(ev, i, problems)
      p = {}
      id = ev['testcase_id']
      problems << "events[#{i}].testcase_id must be a positive integer" unless id.is_a?(Integer) && id.between?(1, INT_MAX)
      problems << "events[#{i}].result must be one of #{RESULTS.join(', ')}" unless ev['result'].is_a?(String) && RESULTS.include?(ev['result'])
      p['testcase_id'] = id
      p['result'] = ev['result']
      %w[time_ms memory_kb].each do |k|
        next unless ev.key?(k) && !ev[k].nil?
        int?(ev[k]) ? p[k] = ev[k] : problems << "events[#{i}].#{k} must be a non-negative integer"
      end
      if ev.key?('score') && !ev['score'].nil?
        ev['score'].is_a?(Numeric) && ev['score'].to_f.finite? ? p['score'] = ev['score'] : problems << "events[#{i}].score must be a number"
      end
      { 'result_text' => RESULT_TEXT_LIMIT, 'isolate_message' => ISOLATE_MESSAGE_LIMIT }.each do |k, limit|
        next unless ev.key?(k) && !ev[k].nil?
        ev[k].is_a?(String) ? p[k] = ev[k][0, limit] : problems << "events[#{i}].#{k} must be a string"
      end
      EXTRA_INTS.each { |k| p[k] = ev[k] if int?(ev[k]) }
      p
    end

    def int?(v) = v.is_a?(Integer) && v.between?(0, INT_MAX)

    def parse_at(v)
      return Time.current unless v.is_a?(String) && v.size <= 40
      Time.iso8601(v)
    rescue ArgumentError
      Time.current
    end

    # A testcase id outside the job's snapshot rejects the whole request.
    def check_snapshot!(job, events)
      ids = Array(job.envelope.dig('dataset', 'testcases')).map { |t| t['id'] }.to_set
      bad = events.select { |e| e[:type] == 'testcase' && !ids.include?(e[:payload]['testcase_id']) }
      return if bad.empty?
      raise Invalid.new('testcase outside the snapshot', bad.map { |e| "seq #{e[:seq]}: testcase #{e[:payload]['testcase_id']} is not in the snapshot" })
    end

    # The attempt's stored events plus this request's must stay within the cap
    # (a resent event counts here though it is not stored again: a correct
    # agent is nowhere near the cap). Raises Invalid (422); nothing written.
    def check_event_cap!(job, events)
      cap = Array(job.envelope.dig('dataset', 'testcases')).size * EVENTS_PER_TESTCASE + EVENTS_EXTRA
      stored = JudgeJobEvent.where(job_id: job.id, attempt: job.attempts).count
      return if stored + events.size <= cap
      raise Invalid.new("too many events for this attempt: at most #{cap}",
                        ["events: #{stored} stored for attempt #{job.attempts}, #{events.size} sent, at most #{cap}"])
    end

    def apply(job, writer, ev)
      return unless store(job, ev) # a duplicate: nothing written twice
      pl = ev[:payload]
      case ev[:type]
      when 'compiled'
        writer.compiled(ok: pl['ok'], compiler_message: pl['compiler_message'])
        move_deadline(job, Time.current + Ceiling::WAIT_S)
      when 'run_started'
        move_deadline(job, Time.current + Ceiling.run_s(job.envelope))
      when 'testcase'
        writer.testcase(testcase_id: pl['testcase_id'], fields: testcase_fields(pl))
      end
    end

    # deadline_at moves to `to`, never past the attempt's hard cap. The cap
    # counts from the server's own `claimed` event of this attempt (the one with
    # no seq: an agent's `claimed` event always has one, and its time is the
    # agent's word). Without that event the deadline stays where it is.
    def move_deadline(job, to)
      cap = attempt_cap(job)
      job.update_columns(deadline_at: [to, cap].min) if cap
    end

    def attempt_cap(job)
      return @attempt_cap if defined?(@attempt_cap)
      claimed_at = JudgeJobEvent.where(job_id: job.id, attempt: job.attempts, event_type: 'claimed', seq: nil).order(:id).pick(:at)
      @attempt_cap = claimed_at && Ceiling.cap(claimed_at, job.envelope)
    end

    def testcase_fields(pl)
      f = { result: pl['result'] }
      f[:time] = pl['time_ms'] if pl.key?('time_ms')
      f[:memory] = pl['memory_kb'] if pl.key?('memory_kb')
      f[:score] = pl['score'].to_d if pl.key?('score')
      f[:result_text] = pl['result_text'] if pl.key?('result_text')
      f[:isolate_message] = pl['isolate_message'] if pl.key?('isolate_message')
      f
    end

    # false when (job, attempt, seq) is already on the timeline. The unique
    # index decides a race; the pre-check saves the failed insert.
    def store(job, ev)
      return false if JudgeJobEvent.exists?(job_id: job.id, attempt: job.attempts, seq: ev[:seq])
      JudgeJobEvent.transaction(requires_new: true) do
        JudgeJobEvent.append!(job, type: ev[:type], payload: ev[:payload], worker: @worker, seq: ev[:seq], at: ev[:at])
      end
      true
    rescue ActiveRecord::RecordNotUnique
      false
    end
  end
end
