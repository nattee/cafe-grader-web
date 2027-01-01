require 'test_helper'

# The bounds a worker cannot talk its way past: the hard cap on a job's
# deadline, the cap on claims that spend nothing, and the cap on events per
# attempt.
class JudgePoolBoundsTest < ActiveSupport::TestCase
  include JudgeCompleteHelpers

  def claimed_at(job) = JudgeJobEvent.where(job_id: job.id, attempt: job.attempts, event_type: 'claimed', seq: nil).pick(:at)

  test 'repeated compiled and run_started events never move the deadline past the cap fixed at the claim' do
    job, token = leased
    claim = claimed_at(job)
    cap = JudgePool::Ceiling.cap(claim, job.envelope)
    seq = 0
    # a worker that sends a new `compiled` before each deadline, then a run_started near the cap
    steps = [0, 300, 600, (cap - claim - 30).to_i].map { |o| [o, 'compiled'] } + [[(cap - claim - 10).to_i, 'run_started']]
    steps.each do |offset, type|
      travel_to(claim + offset.seconds) do
        event = type == 'compiled' ? { seq: seq += 1, type: type, ok: true, compiler_message: '' } : { seq: seq += 1, type: type }
        assert_equal :ok, progress(job, token, [event]), "at +#{offset} s"
        assert_operator job.reload.deadline_at, :<=, cap
        job.update_columns(lease_expires_at: 2.minutes.from_now) # a heartbeat
      end
    end
    assert_in_delta cap.to_f, job.reload.deadline_at.to_f, 1.0
    # past the cap the lease check refuses, so nothing moves it any more
    travel_to(cap + 1.second) do
      assert_equal :lost, progress(job, token, [{ seq: seq + 1, type: 'compiled', ok: true, compiler_message: '' }])
    end
  end

  test 'a run_started soon after the claim gets the full run ceiling (below the cap)' do
    job, token = leased
    freeze_time do
      assert_equal :ok, progress(job, token, [{ seq: 1, type: 'run_started' }])
      assert_in_delta (Time.current + JudgePool::Ceiling.run_s(job.envelope)).to_f, job.reload.deadline_at.to_f, 1.0
    end
  end

  test 'the cap counts from the server\'s claimed event, not an agent\'s' do
    job, token = leased
    cap = JudgePool::Ceiling.cap(claimed_at(job), job.envelope)
    progress(job, token, [{ seq: 1, type: 'claimed', at: 1.year.from_now.iso8601 }, { seq: 2, type: 'run_started' }])
    assert_operator job.reload.deadline_at, :<=, cap
  end

  test 'without the claim on the timeline the deadline stays where it is' do
    job, token = leased
    JudgeJobEvent.where(job_id: job.id, event_type: 'claimed').delete_all
    before = job.reload.deadline_at
    assert_equal :ok, progress(job, token, [{ seq: 1, type: 'run_started' }])
    assert_equal before, job.reload.deadline_at
  end

  test 'a release spends nothing until the job has been claimed MAX_CLAIMS times' do
    job, token = leased
    job.update_columns(attempts: JudgePool::MAX_CLAIMS - 1)
    assert_equal 200, release(job, token)
    assert_equal 0, job.reload.spent_attempts
    job, token = leased(job) # claim number MAX_CLAIMS
    assert_equal JudgePool::MAX_CLAIMS, job.attempts
    assert_equal 200, release(job, token)
    assert job.reload.wait?
    assert_equal 1, job.spent_attempts
  end

  test 'a worker that keeps releasing a job ends it: three releases past MAX_CLAIMS are three tries' do
    job, = leased
    job.update_columns(attempts: JudgePool::MAX_CLAIMS - 1, status: Job.statuses[:wait], lease_token: nil)
    JudgePool::MAX_ATTEMPTS.times do
      job, token = leased(job)
      assert_equal 200, release(job, token)
    end
    job.reload
    assert job.error?
    assert_equal JudgePool::MAX_ATTEMPTS, job.spent_attempts
    assert_equal JudgePool::MAX_CLAIMS + 2, job.attempts
    assert_match(/claimed #{JudgePool::MAX_CLAIMS + 2} times/, job.result)
    assert_equal 'grader_error', Submission.find(job.arg).status
  end

  test 'a worker fault past MAX_CLAIMS spends a try too' do
    job, token = leased
    job.update_columns(attempts: JudgePool::MAX_CLAIMS)
    complete(job, token, outcome: 'infrastructure_error', failure: { class: 'disk_full', phase: 'run', message: 'm' })
    assert job.reload.wait?
    assert_equal 1, job.spent_attempts
  end

  test 'an attempt stores at most testcases x 3 + 100 events; past that the request is refused whole' do
    job, token = leased
    cap = snapshot_ids(job).size * 3 + 100
    stored = JudgeJobEvent.where(job_id: job.id, attempt: job.attempts).count # the server's claimed event
    assert_equal :ok, progress(job, token, Array.new(cap - stored) { |i| { seq: i + 1, type: 'note', text: 'n' } })
    err = assert_raises(JudgePool::Invalid) { progress(job, token, [{ seq: cap + 1, type: 'note', text: 'one more' }]) }
    assert_equal "too many events for this attempt: at most #{cap}", err.message
    assert_equal cap, JudgeJobEvent.where(job_id: job.id, attempt: job.attempts).count
  end

  test 'a new attempt starts its own event count' do
    job, token = leased
    cap = snapshot_ids(job).size * 3 + 100
    assert_equal :ok, progress(job, token, Array.new(cap - 1) { |i| { seq: i + 1, type: 'note', text: 'n' } })
    assert_equal 200, release(job, token)
    job, token = leased(job)
    assert_equal :ok, progress(job, token, [{ seq: 1, type: 'note', text: 'second attempt' }])
  end

  test 'a testcase id must be a positive 32-bit integer' do
    job, token = leased
    [0, -1, JudgePool::INT_MAX + 1].each do |bad|
      err = assert_raises(JudgePool::Invalid) { progress(job, token, [{ seq: 1, type: 'testcase', testcase_id: bad, result: 'correct' }]) }
      assert_includes err.details, 'events[0].testcase_id must be a positive integer', bad.to_s
    end
  end
end
