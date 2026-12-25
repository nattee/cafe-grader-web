require 'test_helper'

# The acceptance scenarios of spec 11 that need no real agent. Each is driven
# through the HTTP API with JudgeAgentSim (the sweep, the dial and the
# retention job are the server's own timers: called directly, with the clock
# moved by travel). "Server restarts mid-job" and "cold cache" need a real
# agent: phase 2.9. Transactional: every row is rolled back.
class JudgePoolScenariosTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @sub, @ds = poolable_submission
    Evaluation.where(submission_id: @sub.id).delete_all
    @caps = JudgePool::EnvelopeStore.build(@sub, @ds, priority: 0).dig('job', 'requires')
    @agents = {}
    @a = agent('scn-a')
    @b = agent('scn-b')
  end

  # ---- helpers ----

  def agent(name)
    worker, token = JudgeWorker.issue!(name: name, created_by: users(:admin))
    worker.update_columns(capabilities: @caps)
    @agents[name] = worker
    JudgeAgentSim.new(self, worker, token)
  end

  def set(key, value) = GraderConfiguration.find_by!(key: key).update!(value: value.to_s)

  # A waiting `grade` job for the submission, made the way a submit makes it.
  def pool_job(sub = @sub, priority: 0)
    set 'judge.pool_share', 100
    job = sub.add_judge_job(@ds, priority)
    assert job.jt_grade?, 'the dial at 100 must route the submission to the pool'
    job
  end

  # [job id, lease, envelope] of the one job the agent claims
  def claim(sim)
    body = sim.claim(max: 1)
    assert_equal 200, sim.last_status
    env = body['jobs'].first
    assert env, 'expected a job'
    [env['job']['id'], env['job']['lease']['token'], env]
  end

  def testcase_ids(job) = job.envelope.dig('dataset', 'testcases').map { |t| t['id'] }

  def compiled_event(seq = 1) = { seq: seq, type: 'compiled', ok: true, compiler_message: '' }

  def testcase_event(seq, id, result: 'correct')
    { seq: seq, type: 'testcase', testcase_id: id, result: result, time_ms: 10, memory_kb: 100, score: result == 'correct' ? 1 : 0 }
  end

  # compiled, run_started, then a testcase event each (seq 1, 2, 3...)
  def run_events(job, result: 'correct')
    ev = [compiled_event, { seq: 2, type: 'run_started' }]
    testcase_ids(job).each_with_index { |id, i| ev << testcase_event(3 + i, id, result: result) }
    ev
  end

  def assert_lost(body, sim)
    assert_equal 409, sim.last_status
    assert_equal({ 'error' => 'lost' }, body)
  end

  # everything of the live side, for the byte-for-byte comparison
  def live_state(except_job_id)
    [Submission.find(@sub.id).attributes,
     Evaluation.where(submission_id: @sub.id).order(:id).map(&:attributes),
     Job.where(arg: @sub.id).where.not(id: except_job_id).order(:id).map(&:attributes)]
  end

  # ---- the scenarios, in the order of the spec's table ----

  test 'a complete reply is lost and the agent sends it again (T6)' do
    job = pool_job
    id, lease = claim(@a)
    assert_equal job.id, id
    @a.progress(id, lease, run_events(job))
    assert_equal 200, @a.last_status

    assert_equal({ 'ok' => true }, @a.complete(id, lease, outcome: 'done', max_runtime_ms: 12, peak_memory_kb: 101))
    @sub.reload
    assert_equal 100, @sub.points
    graded_at = @sub.graded_at

    travel 30.seconds do
      assert_equal({ 'ok' => true }, @a.complete(id, lease, outcome: 'done', max_runtime_ms: 12, peak_memory_kb: 101))
      assert_equal 200, @a.last_status
    end
    @sub.reload
    assert_equal graded_at, @sub.graded_at, 'no second score'
    assert_equal 100, @sub.points
    assert_equal 1, JudgeJobEvent.where(job_id: id, event_type: 'completed').count
    assert_equal 'success', job.reload.status
    assert_equal testcase_ids(job).size, Evaluation.where(submission_id: @sub.id).count
  end

  test 'progress arrives twice and out of order: each (attempt, seq) once, one evaluation per testcase (T4)' do
    job = pool_job
    id, lease = claim(@a)
    events = run_events(job)
    shuffled = events.reverse

    2.times do
      assert_equal({ 'ok' => true }, @a.progress(id, lease, shuffled))
      assert_equal 200, @a.last_status
    end
    # a third time, in a different order and cut in two requests
    @a.progress(id, lease, events.first(2))
    @a.progress(id, lease, events.drop(2).reverse)

    stored = JudgeJobEvent.where(job_id: id, attempt: 1).where.not(seq: nil).pluck(:seq)
    assert_equal events.map { |e| e[:seq] }.sort, stored.sort, 'each seq once'
    ids = testcase_ids(job)
    rows = Evaluation.where(submission_id: @sub.id)
    assert_equal ids.sort, rows.pluck(:testcase_id).sort, 'exactly one evaluation row per testcase'

    @a.complete(id, lease, outcome: 'done')
    assert_equal 200, @a.last_status
    assert_equal 100, @sub.reload.points
  end

  test 'a lease expires, a second worker claims, then the first worker\'s late progress arrives (T12, T5)' do
    job = pool_job
    id, lease_a = claim(@a)
    @a.progress(id, lease_a, [compiled_event])
    assert_equal 200, @a.last_status

    travel 125.seconds do # the lease is 120 s
      counts = JudgePool::Sweep.run!
      assert_equal 1, counts[:requeued]
      job.reload
      assert job.wait?
      assert_equal [1, 1], [job.attempts, job.spent_attempts]

      id_b, lease_b = claim(@b)
      assert_equal id, id_b
      refute_equal lease_a, lease_b
      assert_equal 2, job.reload.attempts

      events_before = JudgeJobEvent.where(job_id: id).count
      assert_lost @a.progress(id, lease_a, [testcase_event(2, testcase_ids(job).first)]), @a
      assert_equal 0, Evaluation.where(submission_id: @sub.id).count, 'nothing written'
      assert_equal events_before, JudgeJobEvent.where(job_id: id).count

      assert_equal [id], @a.heartbeat(jobs: [{ job_id: id, lease: lease_a }])['lost'], 'the heartbeat tells the first worker to drop it'
      assert_lost @a.complete(id, lease_a, outcome: 'done'), @a

      # the second worker finishes it
      @b.progress(id, lease_b, run_events(job))
      assert_equal 200, @b.last_status
      @b.complete(id, lease_b, outcome: 'done')
      assert_equal 200, @b.last_status
    end
    assert_equal 100, @sub.reload.points
  end

  test 'a rejudge while a pool job runs: the new generation scores, nothing of the old one survives (T16, T1)' do
    old = pool_job
    id, lease = claim(@a)
    @a.progress(id, lease, [compiled_event, testcase_event(2, testcase_ids(old).first)])
    old_rows = Evaluation.where(submission_id: @sub.id).pluck(:id)
    assert_equal 1, old_rows.size

    fresh = @sub.add_judge_job(@ds, 0) # the rejudge
    assert fresh.jt_grade?
    assert_not_equal old.id, fresh.id
    assert_equal fresh.id, @sub.reload.current_job_id
    old.reload
    assert old.error?
    assert_equal 'superseded by rejudge', old.result
    assert_empty Evaluation.where(id: old_rows), 'no evaluation row of the old generation'

    assert_lost @a.progress(id, lease, [testcase_event(3, testcase_ids(old).last)]), @a
    assert_lost @a.complete(id, lease, outcome: 'done'), @a
    assert_empty Evaluation.where(submission_id: @sub.id)

    id2, lease2 = claim(@a)
    assert_equal fresh.id, id2
    @a.progress(id2, lease2, run_events(fresh))
    @a.complete(id2, lease2, outcome: 'done')
    assert_equal 200, @a.last_status
    @sub.reload
    assert_equal 100, @sub.points
    assert_equal testcase_ids(fresh).size, Evaluation.where(submission_id: @sub.id).count
    assert_empty Evaluation.where(id: old_rows)
  end

  test 'a shadow job that fails three times ends its row failed and leaves the live grading alone (T12, T2)' do
    set 'judge.shadow_share', 100
    live = @sub.add_judge_job(@ds, 0) # the legacy path, with a shadow beside it
    assert live.jt_compile?
    row = ShadowGrading.find_by!(submission_id: @sub.id)
    job = Job.find(row.job_id)
    assert job.shadow
    # give the live side real state, as the legacy path leaves a graded submission
    testcase_ids(job).each_with_index do |tid, i|
      Evaluation.create!(submission_id: @sub.id, testcase_id: tid, result: 'correct', score: 1, time: 10 + i, memory: 100 + i)
    end
    @sub.update_columns(status: Submission.statuses[:done], points: 100, grader_comment: 'P' * testcase_ids(job).size,
                        graded_at: Time.current, compiler_message: 'live compile text')
    assert_operator Evaluation.where(submission_id: @sub.id).count, :>, 0
    before = live_state(job.id)

    3.times do |n|
      travel 61.seconds if n > 0 # the exclusion of the worker that failed it lasts 60 s
      id, lease = claim(@a)
      assert_equal job.id, id
      reply = @a.complete(id, lease, outcome: 'infrastructure_error',
                                     failure: { class: 'agent_exception', phase: 'run', message: 'runner crashed' })
      assert_equal 200, @a.last_status
      assert_equal 'T9', reply['transition']
    end

    job.reload
    assert job.error?
    assert_equal [3, 3], [job.attempts, job.spent_attempts]
    row.reload
    assert_equal 'failed', row.status
    assert_equal 'agent_exception', row.failure['class']
    assert_equal before, live_state(job.id), 'the submission, its evaluations and its live jobs are untouched'
    assert_equal [100, 'done'], [@sub.reload.points, @sub.status]
    assert_equal testcase_ids(job).size, Evaluation.where(submission_id: @sub.id).count
    assert_nil @ds.reload.judge_quarantined_at, 'a shadow job never quarantines a dataset'
    refute @agents['scn-a'].reload.paused_any?
    assert_equal live.id, @sub.reload.current_job_id
  end

  test 'a testcase added to the live dataset while a job runs: complete starts a new generation (T7)' do
    old = pool_job
    id, lease = claim(@a)
    @a.progress(id, lease, run_events(old))
    old_count = testcase_ids(old).size

    tc = @ds.testcases.create!(problem: @ds.problem, num: 99, group: 1, weight: 10, code_name: 'added', input: 'i', sol: 's')
    tc.inp_file.attach(io: StringIO.new('i'), filename: 'in.txt')
    tc.ans_file.attach(io: StringIO.new('s'), filename: 'ans.txt')

    reply = @a.complete(id, lease, outcome: 'done')
    assert_equal 200, @a.last_status
    assert_equal true, reply['regraded']
    old.reload
    assert old.error?
    assert_equal 'dataset changed during grading', old.result
    fresh = Job.find(@sub.reload.current_job_id)
    assert_not_equal old.id, fresh.id
    assert fresh.jt_grade?
    assert fresh.wait?
    assert_equal old_count + 1, testcase_ids(fresh).size
    assert_nil @sub.points, 'not scored from the old snapshot'
    assert_equal 'submitted', @sub.status
    assert_empty Evaluation.where(submission_id: @sub.id)

    id2, lease2 = claim(@a)
    assert_equal fresh.id, id2
    @a.progress(id2, lease2, run_events(fresh))
    @a.complete(id2, lease2, outcome: 'done')
    assert_equal 200, @a.last_status
    assert_equal 100, @sub.reload.points
  end

  test 'a checker replaced while a job waits: the job still fetches the old checker by hash (24 h retention)' do
    @ds.checker.attach(io: StringIO.new("#!/bin/sh\necho old\n"), filename: 'chk')
    old_blob = @ds.checker.blob
    job = pool_job
    old_sha = job.envelope.dig('dataset', 'files', 'checker', 'sha256')
    assert old_sha

    @ds.checker.attach(io: StringIO.new("#!/bin/sh\necho new\n"), filename: 'chk') # replaces it
    new_sha = JudgePool::EnvelopeStore.build(@sub, @ds, priority: 0).dig('dataset', 'files', 'checker', 'sha256')
    assert_not_equal old_sha, new_sha

    id, lease, env = claim(@a)
    assert_equal old_sha, env.dig('dataset', 'files', 'checker', 'sha256'), 'the snapshot names the old checker'
    assert_equal "#!/bin/sh\necho old\n", @a.fetch(old_sha)
    assert_equal 200, @a.last_status

    @a.progress(id, lease, run_events(job))
    @a.complete(id, lease, outcome: 'done')
    assert_equal 200, @a.last_status
    assert_equal 100, @sub.reload.points, 'graded against its snapshot'

    # after the 24 hours the purge job runs and the hash is gone: 410
    travel 25.hours do
      JudgeFilePurgeJob.perform_now(old_blob.id)
      @a.fetch(old_sha)
      assert_equal 410, @a.last_status
    end
  end

  test 'the dial goes to 0 with jobs waiting and leased: waiting ones convert at once, the leased one when its lease expires (T15, T13)' do
    first = pool_job
    other_sub, = poolable_submission(other: true)
    second = pool_job(other_sub)
    id, lease = claim(@a)
    assert_equal first.id, id
    assert second.reload.wait?

    set 'judge.pool_share', 0 # saving the setting runs the reconcile step

    second.reload
    assert second.error?
    assert_equal 'converted to legacy', second.result
    assert Job.find(other_sub.reload.current_job_id).jt_compile?, 'a legacy generation now'
    assert first.reload.process?, 'the leased job is left to finish'

    assert_equal [], @b.claim(max: 5)['jobs']

    # its worker stops renewing: the sweep converts it too
    travel 125.seconds do
      counts = JudgePool::Sweep.run!
      assert_equal 1, counts[:converted]
      first.reload
      assert first.error?
      assert_equal 'converted to legacy', first.result
      assert Job.find(@sub.reload.current_job_id).jt_compile?
      assert_lost @a.progress(id, lease, [compiled_event]), @a
    end
  end

  test 'the dial goes to 0 while a job is leased: the worker completes it normally and the result is scored' do
    job = pool_job
    id, lease = claim(@a)
    @a.progress(id, lease, run_events(job))
    set 'judge.pool_share', 0
    assert job.reload.process?, 'the leased job is left to finish'

    @a.complete(id, lease, outcome: 'done')
    assert_equal 200, @a.last_status
    assert job.reload.success?
    assert_equal 100, @sub.reload.points
    assert_equal 'done', @sub.status
  end

  test 'a hung runner kept alive by heartbeats ends at its ceiling, counted as a job fault (T14)' do
    job = pool_job
    id, lease = claim(@a)
    @a.progress(id, lease, [compiled_event, { seq: 2, type: 'run_started' }])
    ceiling = job.reload.deadline_at
    assert_operator ceiling, :>, Time.current

    # the agent keeps beating every 20 s; the lease never lapses, the runner never finishes
    t0 = Time.current
    steps = 0
    while Time.current + 20.seconds < ceiling
      steps += 1
      travel_to t0 + (steps * 20).seconds
      assert_equal [], @a.heartbeat(jobs: [{ job_id: id, lease: lease }])['lost']
      assert_equal 0, JudgePool::Sweep.run!.values_at(:requeued, :failed, :ceiling, :converted).sum, 'the sweep leaves it alone before the ceiling'
    end
    travel_to ceiling + 5.seconds
    assert_operator job.reload.lease_expires_at, :>, Time.current, 'the lease is still held'

    counts = JudgePool::Sweep.run!
    assert_equal 1, counts[:ceiling]
    job.reload
    assert job.wait?
    assert_equal [1, 1], [job.attempts, job.spent_attempts]
    assert_includes job.excluded_worker_ids, @agents['scn-a'].id
    swept = JudgeJobEvent.where(job_id: id, event_type: 'swept').last
    assert_equal 'timeout', swept.payload['class']
    assert_equal 'ceiling', swept.payload['reason']

    assert_equal [id], @a.heartbeat(jobs: [{ job_id: id, lease: lease }])['lost'], 'the agent is told to kill the runner'
  end

  test 'an initializer fails: the dataset is quarantined, no worker pauses, Release resumes the job (T11, T19)' do
    job = pool_job
    id, lease = claim(@a)
    reply = @a.complete(id, lease, outcome: 'infrastructure_error',
                                   failure: { class: 'initializer_failed', phase: 'init', message: 'exit 2' })
    assert_equal 200, @a.last_status
    assert_equal 'T11', reply['transition']

    assert @ds.reload.judge_quarantined_at
    assert_match(/initializer_failed/, @ds.judge_quarantine_reason)
    job.reload
    assert job.wait?
    assert_equal 0, job.spent_attempts, 'the attempt is not spent'
    @agents.each_value { |w| refute w.reload.paused_any?, 'no worker pauses' }
    assert_equal false, @a.heartbeat['paused']
    assert_equal [], @a.claim(max: 5)['jobs'], 'its jobs wait while it is held'
    assert_equal [], @b.claim(max: 5)['jobs']
    assert_includes JudgePool::Health.lines.map(&:key), :quarantine

    sign_in_as('admin', 'admin')
    post release_dataset_grader_processes_path(dataset_id: @ds.id), as: :turbo_stream
    assert_response :success
    assert_nil @ds.reload.judge_quarantined_at
    assert_not_includes JudgePool::Health.lines.map(&:key), :quarantine

    id2, lease2 = claim(@b)
    assert_equal job.id, id2
    @b.progress(id2, lease2, run_events(job))
    @b.complete(id2, lease2, outcome: 'done')
    assert_equal 100, @sub.reload.points
  end

  test 'the lease sweep stops: the health line is red within 5 minutes' do
    pool_job # something waits, and a worker exists
    t0 = Time.current.change(usec: 0)
    travel_to(t0) { JudgeTaskRun.record('judge_lease_sweep') { JudgePool::Sweep.run! } }

    travel_to(t0 + 4.minutes + 59.seconds) do
      assert_not_includes JudgePool::Health.lines.map(&:key), :sweep
    end
    travel_to(t0 + 5.minutes + 1.second) do
      line = JudgePool::Health.lines.find { |l| l.key == :sweep }
      assert line, 'the sweep line is red'
      assert_equal :red, line.level
      assert_match(/last ran 5 min ago/, line.text)
    end
    # the recurring task really records its run
    command = YAML.load_file(Rails.root.join('config/recurring.yml'), aliases: true).dig('production', 'judge_lease_sweep', 'command')
    assert_includes command, "JudgeTaskRun.record('judge_lease_sweep')"
    # a run puts it right
    travel_to(t0 + 6.minutes) do
      JudgeTaskRun.record('judge_lease_sweep') { JudgePool::Sweep.run! }
      assert_not_includes JudgePool::Health.lines.map(&:key), :sweep
    end
  end
end
