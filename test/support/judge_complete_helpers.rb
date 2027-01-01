# Shared setup for the tests of complete, release and the failure report
# (Task 9): a worker, a poolable submission, and helpers that claim a job,
# run it (as the progress events an agent would send) and call the services.
module JudgeCompleteHelpers
  def self.included(base)
    base.setup do
      @sub, @ds = poolable_submission
      @env = JudgePool::EnvelopeStore.build(@sub, @ds, priority: 0)
      @worker = jc_new_worker('cw1')
      @other = jc_new_worker('cw2')
      Evaluation.where(submission_id: @sub.id).delete_all # the fixture submission carries rows
    end
  end

  def jc_new_worker(name)
    w, _ = JudgeWorker.issue!(name: name, created_by: users(:admin))
    w.update_columns(capabilities: %w[lang:cpp])
    w
  end

  def worker = @worker

  # A new waiting `grade` job for `sub` (the current generation); not claimed.
  def enqueue_poolable(sub: @sub, same_dataset: false)
    if same_dataset && sub == @sub
      sub = @sub.dup
      sub.number = (Submission.where(user_id: sub.user_id, problem_id: sub.problem_id).maximum(:number) || 0) + 1
      sub.save!(validate: false)
    end
    env = @env.deep_dup
    env['job']['requires'] = ['lang:cpp']
    job = Job.add_grade_job(sub, @ds, 0, envelope: env)
    job.update_columns(requires: ['lang:cpp'])
    sub.update_columns(current_job_id: job.id)
    job
  end

  # Claims one poolable job by @worker; [job, token]. Pass a job to claim it again.
  def leased(job = nil)
    job ||= enqueue_poolable
    got = JudgePool::Claim.new(@worker, max: 1, capabilities: %w[lang:cpp]).call
    assert_equal [job.id], got.map(&:id)
    [job.reload, got.first.lease_token]
  end

  def snapshot_ids(job) = job.envelope.dig('dataset', 'testcases').map { |t| t['id'] }

  def progress(job, token, events, worker: @worker)
    JudgePool::Progress.new(job.id, worker: worker, token: token, events: events).call
  end

  # Claimed, compiled ok, and a testcase event for the first `upto` testcases
  # (all by default).
  def leased_and_run(result: 'correct', upto: nil, job: nil)
    job, token = leased(job)
    ids = snapshot_ids(job)
    ids = ids.first(upto) if upto
    events = [{ seq: 1, type: 'compiled', ok: true, compiler_message: '' }, { seq: 2, type: 'run_started' }]
    ids.each_with_index do |id, i|
      events << { seq: 3 + i, type: 'testcase', testcase_id: id, result: result, time_ms: 10 + i, memory_kb: 100 + i,
                  score: result == 'correct' ? 1 : 0 }
    end
    assert_equal :ok, progress(job, token, events)
    [job.reload, token]
  end

  # Result(status:, body:)
  def complete(job, token, worker: @worker, **body)
    JudgePool::Complete.new(job.id, worker: worker, token: token, body: body.deep_stringify_keys).call
  end

  def release(job, token, worker: @worker)
    JudgePool::Release.new(job.id, worker: worker, token: token).call
  end
end
