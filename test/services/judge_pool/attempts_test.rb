require 'test_helper'

# `attempts` counts the claims of a job and never goes down (it numbers the
# events: (job, attempt, seq) is unique over the job's whole life);
# `spent_attempts` counts what counts against MAX_ATTEMPTS. Each test runs a
# SECOND attempt to the end: a seq the first attempt used must not be dropped.
class JudgePoolAttemptsTest < ActiveSupport::TestCase
  include JudgeCompleteHelpers

  def infra(job, token, klass, phase = 'run')
    complete(job, token, outcome: 'infrastructure_error', failure: { class: klass, phase: phase, message: 'm' })
  end

  def assert_second_attempt_completes(job, attempt)
    job, token = leased_and_run(result: 'correct', job: job)
    assert_equal attempt, job.attempts
    assert_equal attempt, job.envelope_for_claim(base_url: 'http://x', server_name: 's')['job']['attempt']
    assert_equal snapshot_ids(job).size, Evaluation.where(submission_id: job.arg).count, 'every evaluation is stored'
    assert_equal 200, complete(job, token, outcome: 'done').status
    sub = Submission.find(job.arg)
    assert_equal 'done', sub.status
    assert_equal 100, sub.points
  end

  test 'a release gives the attempt back but not its number: the next attempt starts at seq 1 and is stored whole' do
    job, token = leased_and_run(result: 'correct', upto: 2)
    assert_equal 200, release(job, token)
    assert_equal 1, job.reload.attempts
    assert_second_attempt_completes(job, 2)
  end

  test 'a worker fault (T10) does not reuse the attempt number' do
    job, token = leased_and_run(result: 'correct', upto: 2)
    infra(job, token, 'disk_full', 'fetch')
    assert_second_attempt_completes(job.reload, 2)
  end

  test 'a dataset fault (T11) does not reuse the attempt number once the quarantine is cleared' do
    job, token = leased_and_run(result: 'correct', upto: 2)
    infra(job, token, 'initializer_failed', 'init')
    Dataset.where(id: job.dataset_id).update_all(judge_quarantined_at: nil, judge_quarantine_reason: nil)
    assert_second_attempt_completes(job.reload, 2)
  end

  test 'a capability fault and a server fault do not reuse it either' do
    job, token = leased_and_run(result: 'correct', upto: 2)
    infra(job, token, 'net_gate_missing', 'init')
    job, token = leased_and_run(result: 'correct', upto: 2, job: job.reload)
    infra(job, token, 'fetch_failed', 'fetch')
    assert_second_attempt_completes(job.reload, 3)
  end

  test 'three job faults end the job on the third, whatever unspent requeues came between' do
    job, token = leased
    infra(job, token, 'agent_exception')
    assert_equal [1, 1], job.reload.then { |j| [j.attempts, j.spent_attempts] }
    job.update_columns(updated_at: 2.minutes.ago)
    job, token = leased(job)
    release(job, token)
    assert_equal [2, 1], job.reload.then { |j| [j.attempts, j.spent_attempts] }
    job.update_columns(updated_at: 2.minutes.ago) # lift the exclusion
    job, token = leased(job)
    infra(job, token, 'isolate_failed')
    job.update_columns(updated_at: 2.minutes.ago)
    job, token = leased(job)
    infra(job, token, 'disk_full', 'fetch')
    assert_equal [4, 2], job.reload.then { |j| [j.attempts, j.spent_attempts] }
    assert job.wait?
    job.update_columns(updated_at: 2.minutes.ago)
    job, token = leased(job)
    infra(job, token, 'timeout')
    job.reload
    assert job.error?
    assert_equal 5, job.attempts
    assert_equal 3, job.spent_attempts
    assert_equal 'grader_error', Submission.find(job.arg).status
  end

  test 'Retry after the give-up starts the spent count again and keeps the attempt number; the next run is stored' do
    job, token = leased_and_run(result: 'correct', upto: 1)
    3.times do |i|
      infra(job, token, 'agent_exception')
      break if i == 2
      job.update_columns(updated_at: 2.minutes.ago)
      job, token = leased(job)
    end
    job.reload
    assert job.error?
    assert_equal [3, 3], [job.attempts, job.spent_attempts]
    assert job.retry_from_error!
    job.reload
    assert job.wait?
    assert_equal [3, 0], [job.attempts, job.spent_attempts]
    assert_second_attempt_completes(job, 4)
  end
end
