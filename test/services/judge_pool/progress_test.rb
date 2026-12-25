require 'test_helper'

class JudgePoolProgressTest < ActiveSupport::TestCase
  setup do
    @sub, @ds = poolable_submission
    @env = JudgePool::EnvelopeStore.build(@sub, @ds, priority: 0)
    @worker = new_worker('pw1')
    @other = new_worker('pw2')
    Evaluation.where(submission_id: @sub.id).delete_all # the fixture submission carries rows
  end

  def new_worker(name)
    w, _ = JudgeWorker.issue!(name: name, created_by: users(:admin))
    w.update_columns(capabilities: %w[lang:cpp])
    w
  end

  # Claims one poolable job; [job, token]. Pass a job to claim it again.
  def leased(job = nil)
    unless job
      env = @env.deep_dup
      env['job']['requires'] = ['lang:cpp']
      job = Job.add_grade_job(@sub, @ds, 0, envelope: env)
      job.update_columns(requires: ['lang:cpp'])
      @sub.update_columns(current_job_id: job.id)
    end
    got = JudgePool::Claim.new(@worker, max: 1, capabilities: %w[lang:cpp]).call
    assert_equal [job.id], got.map(&:id)
    [job.reload, got.first.lease_token]
  end

  def progress(job, token, events, worker: @worker)
    JudgePool::Progress.new(job.id, worker: worker, token: token, events: events).call
  end

  test 'the claim is on the timeline, written by the server with no seq' do
    job, = leased
    ev = JudgeJobEvent.where(job_id: job.id).sole
    assert_equal 'claimed', ev.event_type
    assert_nil ev.seq
    assert_equal 1, ev.attempt
    assert_equal @worker.id, ev.judge_worker_id
  end

  test 'T4: events are stored once and extend the lease' do
    job, token = leased
    job.update_columns(lease_expires_at: 10.seconds.from_now)
    2.times { assert_equal :ok, progress(job, token, [{ seq: 1, type: 'note', text: 'cache miss' }]) }
    assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'note').count
    assert_in_delta 120, job.reload.lease_expires_at - Time.current, 2
  end

  test 'compiled sets today\'s fields and restarts the deadline for the wait' do
    job, token = leased
    progress(job, token, [{ seq: 1, type: 'compiled', ok: true, compiler_message: 'w' * 20_000, elapsed_ms: 900 }])
    sub = Submission.find(job.arg)
    assert_equal 'compilation_success', sub.status
    assert_equal 15_000, sub.compiler_message.length
    assert_in_delta 600, job.reload.deadline_at - Time.current, 2
    assert_equal 15_000, JudgeJobEvent.find_by(job_id: job.id, event_type: 'compiled').payload['compiler_message'].length
  end

  test 'a failed compile is a compilation error with 0 points' do
    job, token = leased
    progress(job, token, [{ seq: 1, type: 'compiled', ok: false, compiler_message: 'error: x' }])
    sub = Submission.find(job.arg)
    assert_equal 'compilation_error', sub.status
    assert_equal 0, sub.points
  end

  test 'testcase events arriving twice and out of order leave one row each' do
    job, token = leased
    ids = job.envelope.dig('dataset', 'testcases').map { |t| t['id'] }
    evs = ids.each_with_index.map { |id, i| { seq: i + 1, type: 'testcase', testcase_id: id, result: 'correct', time_ms: 12, memory_kb: 900, score: 1 } }
    progress(job, token, evs.reverse)
    progress(job, token, evs)
    assert_equal ids.sort, Evaluation.where(submission_id: job.arg).pluck(:testcase_id).sort
    assert_equal ids.size, JudgeJobEvent.where(job_id: job.id, event_type: 'testcase').count
    e = Evaluation.find_by(submission_id: job.arg, testcase_id: ids.first)
    assert_equal [12, 900, 'correct'], [e.time, e.memory, e.result]
  end

  test 'testcase text is cut to the column limits' do
    job, token = leased
    id = job.envelope.dig('dataset', 'testcases', 0, 'id')
    progress(job, token, [{ seq: 1, type: 'testcase', testcase_id: id, result: 'wrong', result_text: 'r' * 900, isolate_message: 'i' * 900 }])
    e = Evaluation.find_by(submission_id: job.arg, testcase_id: id)
    assert_equal [250, 255], [e.result_text.length, e.isolate_message.length]
  end

  test 'a note is cut to 1 KB' do
    job, token = leased
    progress(job, token, [{ seq: 1, type: 'note', text: 'é' * 2000 }])
    assert_operator JudgeJobEvent.find_by(job_id: job.id, event_type: 'note').payload['text'].bytesize, :<=, 1024
  end

  test 'run_started restarts the deadline for the run' do
    job, token = leased
    progress(job, token, [{ seq: 1, type: 'run_started' }])
    assert_in_delta JudgePool::Ceiling.run_s(job.envelope), job.reload.deadline_at - Time.current, 2
  end

  test 'a testcase outside the snapshot rejects the whole request' do
    job, token = leased
    good = job.envelope.dig('dataset', 'testcases', 0, 'id')
    assert_raises(JudgePool::Invalid) do
      progress(job, token, [{ seq: 1, type: 'testcase', testcase_id: good, result: 'correct' },
                            { seq: 2, type: 'testcase', testcase_id: 0, result: 'correct' }])
    end
    assert_empty Evaluation.where(submission_id: job.arg)
    assert_empty JudgeJobEvent.where(job_id: job.id, attempt: 1).where.not(seq: nil)
  end

  test 'malformed requests are Invalid and write nothing' do
    job, token = leased
    bad = [
      [], 'x', nil, (1..501).map { |i| { seq: i, type: 'note', text: 'a' } },
      ['str'], [{ type: 'note', text: 'a' }], [{ seq: 0, type: 'note', text: 'a' }], [{ seq: '1', type: 'note', text: 'a' }],
      [{ seq: 1, type: 'bogus' }], [{ seq: 1, type: 'note' }], [{ seq: 1, type: 'compiled', ok: 'yes', compiler_message: 'x' }],
      [{ seq: 1, type: 'compiled', ok: true }], [{ seq: 1, type: 'testcase', testcase_id: 1, result: 'waiting' }],
      [{ seq: 1, type: 'testcase', result: 'correct' }]
    ]
    bad.each { |events| assert_raises(JudgePool::Invalid, events.inspect[0, 60]) { progress(job, token, events) } }
    assert_equal 0, JudgeJobEvent.where(job_id: job.id).where.not(seq: nil).count
  end

  test 'T5: a stale lease writes nothing' do
    job, token = leased
    assert_equal :lost, progress(job, 'x' * 32, [{ seq: 1, type: 'note', text: 'late' }])
    assert_equal :lost, progress(job, token, [{ seq: 1, type: 'note', text: 'x' }], worker: @other)
    assert_empty JudgeJobEvent.where(job_id: job.id, event_type: 'note')
  end

  test 'a lost request with a compiled event leaves the submission alone' do
    job, token = leased
    @sub.update_columns(current_job_id: job.id + 1)
    assert_equal :lost, progress(job, token, [{ seq: 1, type: 'compiled', ok: false, compiler_message: 'x' }])
    assert_not_equal 'compilation_error', @sub.reload.status
  end

  test 'a testcase deleted from the database is on the timeline and writes no evaluation' do
    job, token = leased
    id = job.envelope.dig('dataset', 'testcases', 0, 'id')
    Testcase.find(id).destroy
    assert_equal :ok, progress(job, token, [{ seq: 1, type: 'testcase', testcase_id: id, result: 'correct' }])
    assert_empty Evaluation.where(submission_id: job.arg, testcase_id: id)
    assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'testcase').count
  end

  test 'a new attempt starts again at seq 1' do
    job, token = leased
    progress(job, token, [{ seq: 1, type: 'note', text: 'a' }])
    job.update_columns(status: Job.statuses[:wait], updated_at: 2.minutes.ago)
    job2, token2 = leased(job)
    assert_equal 2, job2.attempts
    assert_equal :ok, progress(job2, token2, [{ seq: 1, type: 'note', text: 'b' }])
    assert_equal 2, JudgeJobEvent.where(job_id: job.id, event_type: 'note').count
  end

  test 'a double insert that races past the pre-check is a duplicate, not an error' do
    job, token = leased
    real = JudgeJobEvent.method(:exists?)
    JudgeJobEvent.stub(:exists?, false) do
      assert_equal :ok, progress(job, token, [{ seq: 1, type: 'note', text: 'a' }])
      assert_equal :ok, progress(job, token, [{ seq: 1, type: 'note', text: 'a' }])
    end
    assert_equal 1, JudgeJobEvent.where(job_id: job.id, event_type: 'note').count
  end

  test 'a shadow job never writes the submission' do
    job, token = leased
    job.update_columns(shadow: true)
    assert_equal :ok, progress(job, token, [{ seq: 1, type: 'compiled', ok: false, compiler_message: 'x' }])
    assert_not_equal 'compilation_error', @sub.reload.status
  end

  test 'the legacy chain costs two timeline inserts per job' do
    # one legacy job: claimed + completed
    Job.delete_all
    j = @sub.add_judge_job(@ds, 0, route: :legacy)
    before = JudgeJobEvent.count
    Job.take_oldest_waiting_job(GraderProcess.create!(worker_id: 1, box_id: 3, enabled: true)).report(EngineResponse::Result.success)
    assert_equal 2, JudgeJobEvent.count - before
    assert_equal 2, JudgeJobEvent.where(job_id: j.id).count
  end
end
