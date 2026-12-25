require 'test_helper'

class JudgePoolClaimTest < ActiveSupport::TestCase
  setup do
    @sub, @ds = poolable_submission
    @env = JudgePool::EnvelopeStore.build(@sub, @ds, priority: 0)
    @w = new_worker('cw1', %w[lang:cpp])
    @other = new_worker('cw2', %w[lang:cpp])
  end

  def new_worker(name, caps)
    w, _ = JudgeWorker.issue!(name: name, created_by: users(:admin))
    w.update_columns(capabilities: caps)
    w
  end

  def job(requires: ['lang:cpp'], dataset: @ds, priority: 0)
    env = @env.deep_dup
    env['job']['requires'] = requires
    sub = @sub.dup
    sub.number = (Submission.where(user_id: sub.user_id, problem_id: sub.problem_id).maximum(:number) || 0) + 1
    sub.save!(validate: false)
    j = Job.add_grade_job(sub, dataset, priority, envelope: env)
    j.update_columns(requires: requires)
    sub.update_columns(current_job_id: j.id)
    j
  end

  def quarantined_dataset
    d = @ds.dup
    d.save!(validate: false)
    d.update_columns(judge_quarantined_at: Time.current)
    d
  end

  def claim(worker, max:, capabilities: nil)
    JudgePool::Claim.new(worker, max: max, capabilities: capabilities || worker.capabilities).call
  end

  test 'T3: a claim leases the job' do
    j = job
    got = claim(@w, max: 1)
    assert_equal [j.id], got.map(&:id)
    j.reload
    assert j.process?
    assert_equal 1, j.attempts
    assert_equal @w.id, j.judge_worker_id
    assert_match(/\A\h{32}\z/, j.lease_token)
    assert_in_delta 120, j.lease_expires_at - Time.current, 2
    assert_in_delta JudgePool::Ceiling.claim_s(j.envelope), j.deadline_at - Time.current, 2
  end

  test 'unclaimable jobs at the head of the queue do not hide claimable ones' do
    5.times { job(requires: ['lang:java']) }
    q = quarantined_dataset
    3.times { job(dataset: q) }
    mine = job
    assert_equal [mine.id], claim(@w, max: 1).map(&:id)
  end

  test 'priority first, then age' do
    a = job
    b = job(priority: 5)
    assert_equal [b.id, a.id], claim(@w, max: 2).map(&:id)
  end

  test 'requires must be a subset of the capabilities' do
    job(requires: %w[lang:cpp net])
    assert_empty claim(@w, max: 1)
    assert_equal 1, claim(@w, max: 1, capabilities: %w[lang:cpp net cg]).size
  end

  test 'a job that requires nothing is claimable by a worker with no capabilities' do
    j = job(requires: [])
    assert_equal [j.id], claim(@w, max: 1, capabilities: []).map(&:id)
  end

  test 'an excluded worker waits 60 s; another worker does not' do
    j = job
    j.update_columns(excluded_worker_ids: [@w.id])
    assert_empty claim(@w, max: 1)
    assert_equal [j.id], claim(@other, max: 1).map(&:id)
    j.update_columns(status: Job.statuses[:wait], updated_at: 61.seconds.ago)
    assert_equal [j.id], claim(@w, max: 1).map(&:id)
  end

  test 'a paused worker, manual or automatic, gets nothing' do
    job
    @w.update_columns(paused: true)
    assert_empty claim(@w, max: 1)
    @w.update_columns(paused: false, auto_paused_at: Time.current)
    assert_empty claim(@w, max: 1)
  end

  test 'a worker not allowed the grade kind gets nothing' do
    job
    @w.update_columns(allowed_kinds: '')
    assert_equal 1, claim(@w.reload, max: 1).size # blank means every kind
    @w.update_columns(allowed_kinds: 'other')
    assert_empty claim(@w.reload, max: 1)
  end

  test 'max_concurrency counts the jobs this worker already holds' do
    3.times { job }
    @w.update_columns(max_concurrency: 2)
    assert_equal 2, claim(@w, max: 5).size
    assert_empty claim(@w, max: 5)
  end

  test 'max is cut to 16, and a negative or zero max gets nothing' do
    20.times { job }
    assert_equal 16, claim(@w, max: 99).size
    assert_empty claim(@w, max: 0)
    assert_empty claim(@w, max: -3)
  end

  test 'legacy jobs and jobs in other states are never claimed' do
    submissions(:add1_by_admin).add_judge_job(datasets(:ds_add), 0, route: :legacy)
    assert_empty claim(@w, max: 5)
    j = job
    j.update_columns(status: Job.statuses[:process])
    assert_empty claim(@w, max: 5)
  end

  test 'step 1 is a plain SELECT: no locking clause of any kind' do
    sql = JudgePool::Claim.new(@w, max: 3, capabilities: %w[lang:cpp]).candidates_relation(6).to_sql
    assert_match(/\ASELECT `jobs`\.`id` FROM `jobs`/, sql)
    assert_match(/LIMIT 6\z/, sql)
    assert_no_match(/FOR UPDATE|LOCK IN SHARE MODE|SKIP LOCKED/i, sql)
  end

  test 'the queries of a whole claim: one unlocked candidate SELECT, then one locking SELECT per row, by primary key' do
    3.times { job }
    statements = []
    sub = ->(*, payload) { statements << payload[:sql] if payload[:sql] =~ /FROM `jobs`/ && payload[:name] != 'SCHEMA' }
    ActiveSupport::Notifications.subscribed(sub, 'sql.active_record') { claim(@w, max: 2) }
    locking, plain = statements.partition { |s| s.include?('FOR UPDATE') }
    candidate = plain.find { |s| s.include?('JSON_CONTAINS') }
    assert candidate
    assert_no_match(/SKIP LOCKED|FOR UPDATE|LOCK IN SHARE MODE/, candidate)
    assert_equal 2, locking.size
    locking.each do |s|
      assert_match(/WHERE `jobs`\.`id` = \d+ AND `jobs`\.`status` = 0/, s)
      assert_match(/FOR UPDATE SKIP LOCKED\z/, s)
    end
  end

  test 'step 2 re-checks: a candidate another worker took between the steps is not returned and not touched' do
    a = job
    b = job
    claim_obj = JudgePool::Claim.new(@w, max: 2, capabilities: %w[lang:cpp])
    ids = claim_obj.candidate_ids(2)
    assert_equal [a.id, b.id], ids
    # another worker takes `a` after step 1
    a.update_columns(status: Job.statuses[:process], judge_worker_id: @other.id, lease_token: 'theirs', attempts: 1)
    before = Job.find(a.id).attributes
    assert_nil claim_obj.take(a.id)
    assert_equal before, Job.find(a.id).attributes
    assert_equal b.id, claim_obj.take(b.id).id
  end

  test 'step 2 re-checks quarantine and exclusion that landed after step 1' do
    a = job
    c = JudgePool::Claim.new(@w, max: 1, capabilities: %w[lang:cpp])
    assert_equal [a.id], c.candidate_ids(1)
    @ds.update_columns(judge_quarantined_at: Time.current)
    assert_nil c.take(a.id)
    @ds.update_columns(judge_quarantined_at: nil)
    a.update_columns(excluded_worker_ids: [@w.id])
    assert_nil c.take(a.id)
    assert a.reload.wait?
    assert_equal 0, a.attempts
  end

  # ---- the policy is read on the locked worker row (T3) ----

  test 'two claims of one worker at max_concurrency 1: the second take gets nothing and leaves its job alone' do
    a = job
    b = job
    @w.update_columns(max_concurrency: 1)
    c1 = JudgePool::Claim.new(@w, max: 2, capabilities: %w[lang:cpp])
    c2 = JudgePool::Claim.new(@w, max: 2, capabilities: %w[lang:cpp])
    assert_equal [a.id, b.id], c1.candidate_ids(1)
    assert_equal [a.id, b.id], c2.candidate_ids(1)
    assert_equal a.id, c1.take(a.id).id
    before = Job.find(b.id).attributes
    assert_nil c2.take(b.id)
    assert_equal before, Job.find(b.id).attributes
  end

  test 'a pause, a revoke or an automatic pause after step 1 stops the claim' do
    {
      'manual pause' => { paused: true },
      'revoke' => { revoked_at: Time.current },
      'automatic pause' => { auto_paused_at: Time.current }
    }.each do |what, change|
      j = job
      c = JudgePool::Claim.new(@w, max: 1, capabilities: %w[lang:cpp])
      assert_includes c.candidate_ids(10), j.id, what
      @w.update_columns(change)
      before = Job.find(j.id).attributes
      assert_nil c.take(j.id), what
      assert_equal before, Job.find(j.id).attributes, what
      @w.update_columns(paused: false, revoked_at: nil, auto_paused_at: nil)
    end
  end

  test 'a lock wait that timed out on the worker row stops the claim; a deadlock only skips that job' do
    a = job
    b = job
    calls = 0
    worker_rows = Object.new
    worker_rows.define_singleton_method(:find_by) { |*| calls += 1; raise ActiveRecord::LockWaitTimeout, 'Lock wait timeout exceeded' }
    JudgeWorker.stub(:lock, worker_rows) { assert_equal [], claim(@w, max: 2) }
    assert_equal 1, calls, 'no second 50-second wait'
    calls = 0
    worker_rows.define_singleton_method(:find_by) { |*| calls += 1; raise ActiveRecord::Deadlocked, 'Deadlock found' }
    JudgeWorker.stub(:lock, worker_rows) { assert_equal [], claim(@w, max: 2) }
    assert_operator calls, :>=, 2, 'a deadlock moves on to the next candidate'
    assert Job.find(a.id).wait?
    assert Job.find(b.id).wait?
  end

  test 'step 2 leaves a job that is no longer its submission\'s current generation' do
    a = job
    c = JudgePool::Claim.new(@w, max: 1, capabilities: %w[lang:cpp])
    assert_equal [a.id], c.candidate_ids(1)
    Submission.find(a.arg).update_columns(current_job_id: a.id + 1)
    before = Job.find(a.id).attributes
    assert_nil c.take(a.id)
    assert_equal before, Job.find(a.id).attributes
  end

  test 'a shadow job is claimed whatever the current generation is' do
    a = job
    a.update_columns(shadow: true)
    Submission.find(a.arg).update_columns(current_job_id: nil)
    assert_equal [a.id], claim(@w, max: 1).map(&:id)
  end
end
