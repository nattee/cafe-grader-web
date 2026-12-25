require 'test_helper'

# Dataset quarantine by escalation, release, Send to legacy, the unclaimable list
# (spec 7.6, 7.8 T9 escalation, T14 escalation, T15a, T19).
class JudgePoolQuarantineTest < ActiveSupport::TestCase
  include JudgeCompleteHelpers

  setup { GraderConfiguration.where(key: 'judge.pool_share').update_all(value: '100') }

  def fail_job(job, klass)
    _, token = leased(job)
    complete(job, token, outcome: 'infrastructure_error', failure: { class: klass, phase: 'run', message: 'XX' })
  end

  def quarantined?(job) = Dataset.find(job.dataset_id).judge_quarantined_at.present?

  def new_job = enqueue_poolable(same_dataset: true)

  test 'T9 escalation: three job faults of one class from three jobs of one dataset quarantine it' do
    jobs = Array.new(3) { new_job }
    jobs.each_with_index do |job, i|
      fail_job(job, 'isolate_failed')
      assert_equal i == 2, quarantined?(job)
    end
    ds = Dataset.find(@ds.id)
    assert_equal '3 jobs failed with isolate_failed within 10 minutes', ds.judge_quarantine_reason
    row = AuditLog.where(auditable: ds, action: 'judge_quarantine').sole
    assert_equal 'automatic: fault escalation', row.object_changes['note'][1]
  end

  test 'three faults of one job do not quarantine' do
    job = new_job
    3.times do
      job.update_columns(updated_at: 2.minutes.ago)
      fail_job(job, 'isolate_failed')
    end
    assert job.reload.error?
    refute quarantined?(job)
  end

  test 'three faults of three different classes do not quarantine' do
    jobs = Array.new(3) { new_job }
    jobs.zip(%w[isolate_failed agent_exception timeout]).each { |job, klass| fail_job(job, klass) }
    refute quarantined?(jobs.first)
  end

  test 'faults spread over 11 minutes do not quarantine' do
    t0 = Time.current
    jobs = []
    [0, 6, 11].each do |m|
      travel_to(t0 + m.minutes) do
        jobs << new_job
        fail_job(jobs.last, 'isolate_failed')
        jobs.last.update_columns(status: Job.statuses[:error]) # out of the queue, so the next claim finds the next job
      end
    end
    refute quarantined?(jobs.first)
  end

  test 'T14 escalation: three ceiling sweeps of three jobs of one dataset quarantine it' do
    jobs = Array.new(3) { new_job }
    jobs.each_with_index do |job, i|
      leased(job)
      job.update_columns(deadline_at: 1.second.ago)
      JudgePool::Sweep.run!
      assert_equal i == 2, quarantined?(job)
    end
    assert_equal '3 jobs failed with timeout within 10 minutes', Dataset.find(@ds.id).judge_quarantine_reason
    row = AuditLog.where(auditable_type: 'Dataset', auditable_id: @ds.id, action: 'judge_quarantine').order(:id).last
    assert_equal JudgePool::Sweep::ACTOR_NOTE, row.actor_note, 'the sweep names itself in the audit row'
    assert_nil Current.actor_note, 'and leaves no note behind'
  end

  test 'escalation failing never stops the sweep' do
    job, = leased
    job.update_columns(deadline_at: 1.second.ago)
    JudgePool::Quarantine.stub(:escalate!, ->(*) { raise 'boom' }) do
      assert_equal 1, JudgePool::Sweep.run![:ceiling]
    end
    assert job.reload.wait?
  end

  test 'the escalation count is one query' do
    n = 0
    sub = ->(*, payload) { n += 1 if payload[:sql] =~ /judge_job_events/ && payload[:name] != 'SCHEMA' }
    ActiveSupport::Notifications.subscribed(sub, 'sql.active_record') do
      JudgePool::Quarantine.recent_fault_jobs(@ds.id, 'timeout')
    end
    assert_equal 1, n
  end

  test 'set! is guarded: the first reason wins and only one audit row is written' do
    assert JudgePool::Quarantine.set!(@ds, reason: 'a' * 400, note: 'n1')
    refute JudgePool::Quarantine.set!(@ds, reason: 'second', note: 'n2')
    assert_equal 255, @ds.reload.judge_quarantine_reason.length
    assert_equal 1, AuditLog.where(auditable: @ds, action: 'judge_quarantine').count
  end

  test 'T19: release makes the waiting jobs claimable again and the audit row names the admin' do
    JudgePool::Quarantine.set!(@ds, reason: 'bad', note: 'n')
    job = enqueue_poolable
    assert_empty JudgePool::Claim.new(@worker, max: 1, capabilities: %w[lang:cpp]).call
    Current.set(user: users(:admin)) { assert JudgePool::Quarantine.release!(@ds) }
    assert_equal [job.id], JudgePool::Claim.new(@worker, max: 1, capabilities: %w[lang:cpp]).call.map(&:id)
    row = AuditLog.where(auditable: @ds, action: 'judge_quarantine_release').sole
    assert_equal users(:admin).id, row.user_id
    assert_equal ['bad', nil], row.object_changes['reason']
    refute JudgePool::Quarantine.release!(@ds) # nothing to release: no second row
    assert_equal 1, AuditLog.where(auditable: @ds, action: 'judge_quarantine_release').count
  end

  test 'list: the dataset, its waiting jobs and its last three failure reports' do
    assert_empty JudgePool::Quarantine.list
    3.times { fail_job(new_job, 'isolate_failed') } # the third quarantines it
    waiting = enqueue_poolable
    rows = JudgePool::Quarantine.list
    assert_equal 1, rows.size
    r = rows.first
    assert_equal @ds.id, r[:dataset].id
    assert_equal Job.where(status: :wait, job_type: :grade, dataset_id: @ds.id).count, r[:waiting]
    assert_includes Job.where(dataset_id: @ds.id, status: :wait).pluck(:id), waiting.id
    assert_equal r[:dataset].judge_quarantine_reason, r[:reason]
    assert_operator r[:reports].size, :<=, 3
    assert_equal 3, r[:reports].size
    assert_equal 'isolate_failed', r[:reports].first[:report]['class']
  end

  test 'a job no usable worker can take is listed after 5 minutes, by what it requires' do
    job = enqueue_poolable
    job.update_columns(requires: %w[lang:cpp net])
    @worker.update_columns(last_heartbeat: Time.current) # it has no net
    assert_empty JudgeRouting.unclaimable
    travel 5.minutes + 1.second do
      @worker.update_columns(last_heartbeat: Time.current)
      assert_equal [{ requires: %w[lang:cpp net], count: 1, job_ids: [job.id] }], JudgeRouting.unclaimable
      @worker.update_columns(capabilities: %w[lang:cpp net])
      assert_empty JudgeRouting.unclaimable
    end
  end

  test 'a worker whose heartbeat is a minute old, a paused or a revoked one does not count as able' do
    job = enqueue_poolable
    travel 6.minutes do
      @worker.update_columns(last_heartbeat: 61.seconds.ago)
      @other.update_columns(last_heartbeat: Time.current, paused: true)
      assert_equal [job.id], JudgeRouting.unclaimable.flat_map { |g| g[:job_ids] }
      @other.update_columns(paused: false, revoked_at: Time.current)
      assert_equal [job.id], JudgeRouting.unclaimable.flat_map { |g| g[:job_ids] }
      @other.update_columns(revoked_at: nil, auto_paused_at: Time.current)
      assert_equal [job.id], JudgeRouting.unclaimable.flat_map { |g| g[:job_ids] }
      @other.update_columns(auto_paused_at: nil)
      assert_empty JudgeRouting.unclaimable
    end
  end

  test 'with no usable worker every waiting job older than 5 minutes is listed under requires []' do
    job = enqueue_poolable
    job.update_columns(requires: nil)
    travel 6.minutes do
      assert_equal [{ requires: [], count: 1, job_ids: [job.id] }], JudgeRouting.unclaimable
    end
  end

  test 'shadow jobs and jobs younger than 5 minutes are not listed' do
    job = enqueue_poolable
    job.update_columns(requires: %w[net])
    assert_empty JudgeRouting.unclaimable # unable, but only just created
    job.update_columns(shadow: true)
    travel 6.minutes do
      assert_empty JudgeRouting.unclaimable
    end
  end

  test 'T15a: Send to legacy converts with the pool route off and writes one audit row' do
    job = enqueue_poolable
    job.update_columns(requires: %w[lang:cpp net])
    Current.set(user: users(:admin)) { assert_equal 1, JudgeRouting.send_to_legacy!([job]) }
    assert job.reload.error?
    assert Job.find(Submission.find(job.arg).current_job_id).jt_compile?
    row = AuditLog.where(action: 'send_to_legacy').sole
    assert_equal users(:admin).id, row.user_id
    assert_equal [nil, 1], row.object_changes['converted_count']
    assert_equal [nil, %w[lang:cpp net]], row.object_changes['requires']
  end

  test 'T15a: a job no longer waiting is skipped; ids work; no audit row when nothing converted; console call has no user' do
    job, = leased
    assert_equal 0, JudgeRouting.send_to_legacy!([job.id])
    assert_equal 0, AuditLog.where(action: 'send_to_legacy').count
    other = new_job # another submission: converting one must not supersede the leased job
    assert_equal 1, JudgeRouting.send_to_legacy!([other.id, job.id])
    row = AuditLog.where(action: 'send_to_legacy').sole
    assert_nil row.user_id
    assert_equal [nil, 'console'], row.object_changes['actor']
    assert_equal 'Job', row.auditable_type
    assert job.reload.process?
  end

  test 'unclaimable: the only live worker allows no grade kind' do
    job = enqueue_poolable
    travel 6.minutes do
      @worker.update_columns(last_heartbeat: Time.current)
      assert_empty JudgeRouting.unclaimable # able
      @worker.update_columns(allowed_kinds: 'other') # as Claim: its kinds lack grade
      assert_equal [job.id], JudgeRouting.unclaimable.flat_map { |g| g[:job_ids] }
    end
  end

  test 'unclaimable never lists a job of a quarantined dataset, also with no usable worker' do
    job = enqueue_poolable
    JudgePool::Quarantine.set!(@ds, reason: 'x', note: 'n')
    travel 6.minutes do
      assert_empty JudgeRouting.unclaimable
    end
    JudgePool::Quarantine.release!(@ds)
    travel 6.minutes do
      assert_equal [job.id], JudgeRouting.unclaimable.flat_map { |g| g[:job_ids] }
    end
  end

  test 'send_to_legacy! survives a failing job: the others convert and one audit row counts both' do
    jobs = Array.new(3) { new_job }
    real = JudgeRouting.method(:convert_to_legacy!)
    calls = 0
    JudgeRouting.stub(:convert_to_legacy!, ->(*a, **k) { (calls += 1) == 2 ? raise('boom') : real.call(*a, **k) }) do
      assert_equal 2, JudgeRouting.send_to_legacy!(jobs)
    end
    assert_equal 2, jobs.count { |j| j.reload.error? }
    row = AuditLog.where(action: 'send_to_legacy').sole
    assert_equal [nil, 2], row.object_changes['converted_count']
    assert_equal [nil, 1], row.object_changes['failed_count']
  end

  test 'send_to_legacy! skips a shadow job and a nonexistent id' do
    shadow = new_job
    shadow.update_columns(shadow: true)
    assert_equal 0, JudgeRouting.send_to_legacy!([shadow.id, 999_999_999])
    assert shadow.reload.wait?
    assert_equal 0, AuditLog.where(action: 'send_to_legacy').count
  end

  test 'send_to_legacy! takes at most 1000 ids and says it truncated' do
    job = new_job
    ids = [job.id] + (1..1_100).map { |i| 900_000_000_000 + i }
    assert_equal 1, JudgeRouting.send_to_legacy!(ids)
    assert_equal [nil, 1_101], AuditLog.where(action: 'send_to_legacy').sole.object_changes['truncated_from']
  end

  test 'a failed and a swept event of one job count once' do
    job = new_job
    JudgeJobEvent.append!(job, type: 'failed', payload: { class: 'timeout' })
    JudgeJobEvent.append!(job, type: 'swept', payload: { class: 'timeout', reason: 'ceiling' })
    assert_equal 1, JudgePool::Quarantine.recent_fault_jobs(@ds.id, 'timeout')
  end

  test 'faults of three jobs at minutes 0, 4 and 9 quarantine' do
    t0 = Time.current
    jobs = []
    [0, 4, 9].each do |m|
      travel_to(t0 + m.minutes) do
        jobs << new_job
        fail_job(jobs.last, 'isolate_failed')
        jobs.last.update_columns(status: Job.statuses[:error])
      end
    end
    assert quarantined?(jobs.first)
  end
end

# ANALYZE TABLE commits implicitly, so this one runs outside a transaction and
# deletes every row it creates.
class JudgePoolQuarantineIndexTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test 'the escalation count is driven by the (event_type, at) index' do
    ids = nil
    rows = Array.new(200) { |i| { job_id: 900_000_000_001, attempt: 0, seq: i + 1, event_type: 'note', at: Time.current, payload: {} } } +
           Array.new(3) { |i| { job_id: 900_000_000_001, attempt: 1, seq: i + 1, event_type: 'failed', at: Time.current, payload: { class: 'timeout' } } }
    JudgeJobEvent.insert_all(rows)
    ActiveRecord::Base.connection.execute('ANALYZE TABLE judge_job_events')
    rel = JudgePool::Quarantine.fault_events(1, 10.minutes.ago, %w[failed swept])
    plan = ActiveRecord::Base.connection.select_all("EXPLAIN #{rel.to_sql}").to_a
    events = plan.find { |r| r['table'] == 'judge_job_events' }
    assert_equal 'index_judge_job_events_on_event_type_and_at', events['key'],
                 "optimizer chose #{events['key'].inspect} (type #{events['type']})"
    assert_equal 'range', events['type']
  ensure
    JudgeJobEvent.where(job_id: 900_000_000_001).delete_all
  end
end
