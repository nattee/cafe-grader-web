require 'test_helper'

# The failure report: spec 7.8 T9, T10, T10a, T11 (and ruling 11 for fetch_failed).
class JudgePoolFaultsTest < ActionDispatch::IntegrationTest
  include JudgeCompleteHelpers

  def fail_with(job, token, klass, phase = 'run', worker: @worker, **extra)
    complete(job, token, worker: worker, outcome: 'infrastructure_error', failure: { class: klass, phase: phase, message: 'm' }.merge(extra))
  end

  test 'T9: a job fault excludes the worker and spends the attempt; the third ends in a grading error' do
    job, token = leased
    r = complete(job, token, outcome: 'infrastructure_error',
                 failure: { class: 'agent_exception', phase: 'run', message: 'boom', message_for_user: 'Tell the staff.' })
    assert_equal 200, r.status
    assert_equal 'T9', r.body[:transition]
    job.reload
    assert job.wait?
    assert_equal 1, job.attempts
    assert_equal 1, job.spent_attempts
    assert_includes job.excluded_worker_ids, @worker.id
    2.times do
      job.update_columns(updated_at: 2.minutes.ago)
      _, t = leased(job)
      complete(job, t, outcome: 'infrastructure_error',
               failure: { class: 'isolate_failed', phase: 'run', message: 'XX', message_for_user: 'Tell the staff.' })
    end
    assert job.reload.error?
    assert_equal 3, job.attempts
    assert_equal 3, job.spent_attempts
    sub = Submission.find(job.arg)
    assert_equal 'grader_error', sub.status
    assert_equal 'Tell the staff.', sub.grader_comment
  end

  test 'T9 without a message for the user shows the legacy sentence' do
    job, token = leased
    3.times do |i|
      job.update_columns(updated_at: 2.minutes.ago)
      _, token = leased(job) if i > 0
      fail_with(job, token, 'timeout')
    end
    assert job.reload.error?
    assert_equal 'Internal grading error after 3 retries, please rejudge.', Submission.find(job.arg).grader_comment
  end

  test 'T9: the excluded worker does not get the job back for a minute, and does after it' do
    job, token = leased
    fail_with(job, token, 'agent_exception')
    assert_empty JudgePool::Claim.new(@worker, max: 1, capabilities: %w[lang:cpp]).call
    assert_equal [job.id], JudgePool::Claim.new(@other, max: 1, capabilities: %w[lang:cpp]).call.map(&:id)
  end

  test 'T9: after the minute the excluded worker may take the job again' do
    job, token = leased
    fail_with(job, token, 'agent_exception')
    travel 61.seconds do
      assert_equal [job.id], JudgePool::Claim.new(@worker, max: 1, capabilities: %w[lang:cpp]).call.map(&:id)
    end
  end

  test 'T9: the attempt is cleared, evaluations and compile fields' do
    job, token = leased_and_run(result: 'correct')
    fail_with(job, token, 'agent_exception')
    sub = Submission.find(job.arg)
    assert_empty sub.evaluations
    assert_equal 'submitted', sub.status
    assert_nil sub.compiler_message
  end

  test 'T10: a worker fault returns the job unspent, excludes nobody, and is the worker\'s last failure' do
    job, token = leased
    complete(job, token, outcome: 'infrastructure_error', failure: { class: 'disk_full', phase: 'fetch', message: 'ENOSPC', agent_log_tail: 'tail' })
    job.reload
    assert job.wait?
    assert_equal 1, job.attempts
    assert_equal 0, job.spent_attempts
    assert_empty job.excluded_worker_ids
    @worker.reload
    assert_equal 'disk_full', @worker.last_failure['class']
    assert_equal job.id, @worker.last_failure['job_id']
    refute @worker.paused
    assert_nil @worker.auto_paused_at
  end

  test 'T10a: net_gate_missing returns the job unspent and pauses nothing' do
    job, token = leased
    r = complete(job, token, outcome: 'infrastructure_error', failure: { class: 'net_gate_missing', phase: 'init', message: 'gate' })
    assert_equal 'T10a', r.body[:transition]
    job.reload
    assert job.wait?
    assert_equal 1, job.attempts
    assert_equal 0, job.spent_attempts
    assert_empty job.excluded_worker_ids
    assert_equal 'net_gate_missing', @worker.reload.last_failure['class']
    refute @worker.paused_any?
  end

  test 'fetch_failed returns the job unspent with no pause and no last failure (ruling 11)' do
    job, token = leased
    r = fail_with(job, token, 'fetch_failed', 'fetch')
    assert_equal 'server', r.body[:transition]
    job.reload
    assert job.wait?
    assert_equal 1, job.attempts
    assert_equal 0, job.spent_attempts
    assert_empty job.excluded_worker_ids
    assert_nil @worker.reload.last_failure
  end

  test 'T11: initializer_failed quarantines the dataset; its jobs wait unspent and unclaimed' do
    _, plain_token = JudgeWorker.issue!(name: 'sim-w', created_by: users(:admin))
    sim_worker = JudgeWorker.find_by(name: 'sim-w')
    sim_worker.update_columns(capabilities: %w[lang:cpp])
    job, token = leased
    other = enqueue_poolable(same_dataset: true)
    complete(job, token, outcome: 'infrastructure_error', failure: { class: 'initializer_failed', phase: 'init', message: 'exit 1' })
    ds = Dataset.find(job.dataset_id)
    assert ds.judge_quarantined_at
    assert_match(/\Ainitializer_failed: exit 1/, ds.judge_quarantine_reason)
    assert_equal 1, job.reload.attempts
    assert_equal 0, job.spent_attempts
    assert job.wait?
    sim = JudgeAgentSim.new(self, sim_worker, plain_token)
    assert_empty sim.claim(max: 5)['jobs']
    assert other.reload.wait?
    assert AuditLog.where(auditable: ds).order(:id).last.actor_note.include?(@worker.name)
  end

  test 'T11: the quarantine reason is cut to 255 and the first reason is kept' do
    job, token = leased
    complete(job, token, outcome: 'infrastructure_error', failure: { class: 'hash_mismatch', phase: 'fetch', message: 'z' * 5_000 })
    ds = Dataset.find(job.dataset_id)
    assert_equal 255, ds.judge_quarantine_reason.length
    reason = ds.judge_quarantine_reason
    JudgePool::Faults.quarantine!(ds.id, @worker, { 'class' => 'bad_envelope', 'message' => 'later' }) # already quarantined: the first reason stays
    assert_equal reason, ds.reload.judge_quarantine_reason
    assert_equal 1, AuditLog.where(auditable: ds, action: 'judge_quarantine').count
  end

  test 'settle! failing after the commit never changes the answer: the job is requeued and the answer is 200' do
    job, token = leased
    JudgePool::Faults.stub(:settle!, ->(*_a, **_k) { raise 'boom' }) do
      r = complete(job, token, outcome: 'infrastructure_error', failure: { class: 'initializer_failed', phase: 'init', message: 'x' })
      assert_equal 200, r.status
    end
    assert job.reload.wait?
  end

  test 'T11: a first file_gone renews the snapshot; a second quarantines' do
    GraderConfiguration.where(key: 'judge.pool_share').update_all(value: '100') # the new generation is a pool job
    job, token = leased
    r = complete(job, token, outcome: 'infrastructure_error', failure: { class: 'file_gone', phase: 'fetch', message: '410' })
    assert_equal 'T11_resnapshot', r.body[:transition]
    assert job.reload.error?
    assert_equal 'file gone; snapshot renewed', job.result
    newer = Job.find(Submission.find(job.arg).current_job_id)
    assert_equal job.id, newer.resnapshot_of_id
    assert newer.jt_grade?
    assert_nil Dataset.find(job.dataset_id).judge_quarantined_at
    newer.update_columns(requires: ['lang:cpp'])
    _, t2 = leased(newer)
    complete(newer, t2, outcome: 'infrastructure_error', failure: { class: 'file_gone', phase: 'fetch', message: '410' })
    assert Dataset.find(job.dataset_id).judge_quarantined_at
    assert newer.reload.wait?
    assert_equal 1, newer.attempts
    assert_equal 0, newer.spent_attempts
  end

  test 'an unknown class or phase is 422 and changes nothing' do
    job, token = leased
    events = JudgeJobEvent.count
    [{ class: 'nope', phase: 'run' }, { class: 'disk_full', phase: 'sleep' }, { phase: 'run' }, nil, 'x'].each do |f|
      err = assert_raises(JudgePool::Invalid) { complete(job, token, outcome: 'infrastructure_error', failure: f) }
      assert err.details.any?
    end
    assert_raises(JudgePool::Invalid) { complete(job, token, outcome: 'whatever') }
    assert job.reload.process?
    assert_equal 1, job.attempts
    assert_equal events, JudgeJobEvent.count
  end

  test 'the failure report is on the timeline, with its long strings cut' do
    job, token = leased
    complete(job, token, outcome: 'infrastructure_error',
             failure: { class: 'agent_exception', phase: 'run', testcase_id: snapshot_ids(job).first, message: 'm' * 3_000,
                        message_for_user: 'u' * 400, exception: 'e' * 2_000, agent_log_tail: 'é' * 9_000,
                        isolate_meta: { status: 'XX', message: 'iso' }, job_dir: '/var/x', extra: 'dropped' })
    f = JudgeJobEvent.find_by(job_id: job.id, event_type: 'failed')
    assert_equal 2_000, f.payload['message'].length
    assert_equal 250, f.payload['message_for_user'].length
    assert_equal 1_000, f.payload['exception'].length
    assert_operator f.payload['agent_log_tail'].bytesize, :<=, 8_192
    assert f.payload['agent_log_tail'].valid_encoding?
    assert_equal({ 'status' => 'XX', 'message' => 'iso' }, f.payload['isolate_meta'])
    refute f.payload.key?('extra')
    assert_equal 'agent_exception', f.payload['class']
    assert_equal 1, f.attempt
    assert_equal 1, JudgeJobEvent.find_by(job_id: job.id, event_type: 'completed').attempt
  end

  test 'a failure report with a stale lease is 409 and writes nothing' do
    job, token = leased
    events = JudgeJobEvent.count
    assert_equal 409, fail_with(job, 'z' * 32, 'disk_full', 'fetch').status
    assert_equal events, JudgeJobEvent.count
    assert_nil @worker.reload.last_failure
    assert job.reload.process?
  end
end
