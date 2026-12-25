require 'test_helper'

class JudgeRoutingTest < ActiveSupport::TestCase
  def set(key, value)
    GraderConfiguration.find_by!(key: key).update!(value: value.to_s)
  end

  test 'the share selects by submission id, reproducibly' do
    set 'judge.pool_share', '10'
    sub = submissions(:add1_by_admin)
    sub.stub(:id, 109) { assert JudgeRouting.pool?(sub, sub.problem.live_dataset) }
    sub.stub(:id, 110) { refute JudgeRouting.pool?(sub, sub.problem.live_dataset) }
  end

  test 'language and problem lists narrow the share; an empty list narrows nothing' do
    set 'judge.pool_share', '100'
    sub = submissions(:add1_by_admin)
    ds = sub.problem.live_dataset
    assert JudgeRouting.pool?(sub, ds)
    set 'judge.pool_languages', 'nosuchlang'
    refute JudgeRouting.pool?(sub, ds)
    set 'judge.pool_languages', "#{sub.language.name}, other"
    assert JudgeRouting.pool?(sub, ds)
    set 'judge.pool_problems', '999999'
    refute JudgeRouting.pool?(sub, ds)
    set 'judge.pool_problems', " , #{sub.problem_id}"
    assert JudgeRouting.pool?(sub, ds)
  end

  test 'a bad share counts as 0' do
    %w[abc -5 101].each do |v|
      set 'judge.pool_share', v
      refute JudgeRouting.pool?(submissions(:add1_by_admin), datasets(:ds_add))
    end
  end

  test 'the dial is read from the table, not from the per-process cache' do
    GraderConfiguration.get('judge.pool_share') # fills the cache at 0
    GraderConfiguration.find_by!(key: 'judge.pool_share').update_columns(value: '100')
    assert_equal 100, JudgeRouting.settings.pool_share
  end

  test 'no pool without the pool columns' do
    set 'judge.pool_share', '100'
    Job.stub(:pool_schema?, false) do
      refute JudgeRouting.pool?(submissions(:add1_by_admin), datasets(:ds_add))
      assert_equal({ converted: 0, failed: 0 }, JudgeRouting.reconcile!)
    end
  end

  test 'at share 100 add_judge_job stores a grade job with a valid envelope (T1)' do
    set 'judge.pool_share', '100'
    sub, ds = poolable_submission
    sub.evaluations.find_or_create_by!(testcase: ds.testcases.first) { |e| e.result = :correct }
    assert_not_empty sub.evaluations
    job = sub.add_judge_job(ds, -10)
    assert job.jt_grade?
    refute job.shadow
    assert_equal 0, job.attempts
    assert_equal job.id, sub.reload.current_job_id
    assert_equal 'submitted', sub.status
    assert_empty sub.evaluations
    assert_nothing_raised { CafeJudge::Envelope.validate!(job.envelope, files: true) }
    assert_equal job.envelope.dig('job', 'requires'), job.requires
    assert_equal ds.id, job.dataset_id
    assert_equal(-10, job.envelope.dig('job', 'priority'))
  end

  test 'at share 0 add_judge_job makes the legacy compile job' do
    sub, ds = poolable_submission
    job = sub.add_judge_job(ds)
    assert job.jt_compile?
    assert_equal 0, Job.where(job_type: :grade).count
  end

  test 'route legacy never asks the dial' do
    set 'judge.pool_share', '100'
    sub, ds = poolable_submission
    assert sub.add_judge_job(ds, 0, route: :legacy).jt_compile?
  end

  test 'a dataset the envelope cannot describe is graded on the legacy path' do
    set 'judge.pool_share', '100'
    sub = submissions(:add1_by_admin)
    job = nil
    assert_nothing_raised { job = sub.add_judge_job }
    assert job.jt_compile?
  end

  test 'without the pool columns add_judge_job takes the legacy path and never asks the dial' do
    set 'judge.pool_share', '100'
    sub, ds = poolable_submission
    Job.stub(:pool_schema?, false) do
      JudgeRouting.stub(:settings, -> { raise 'the dial was read' }) do
        assert sub.add_judge_job(ds).jt_compile?
      end
    end
    assert_nil sub.reload.current_job_id
  end

  test 'with the judge keys absent add_judge_job takes the legacy path' do
    GraderConfiguration.where(key: JudgeRouting::KEYS).delete_all
    sub, ds = poolable_submission
    assert sub.add_judge_job(ds).jt_compile?
    assert_equal({ converted: 0, failed: 0 }, JudgeRouting.reconcile!)
  end

  test 'a rejudge supersedes a waiting grade job (T16)' do
    set 'judge.pool_share', '100'
    sub, ds = poolable_submission
    old = sub.add_judge_job(ds)
    new = sub.add_judge_job(ds)
    assert old.reload.error?
    assert_equal Job::SUPERSEDED_RESULT, old.result
    assert_equal new.id, sub.reload.current_job_id
  end

  test 'setting the share to 0 converts waiting jobs and leaves a leased one (T15)' do
    set 'judge.pool_share', '100'
    s1, ds = poolable_submission
    waiting = s1.add_judge_job(ds)
    s2, = poolable_submission(other: true)
    leased = s2.add_judge_job(ds)
    leased.update_columns(status: Job.statuses[:process])
    set 'judge.pool_share', '0' # the after_commit hook runs reconcile!
    assert waiting.reload.error?
    assert_equal 'converted to legacy', waiting.result
    legacy = Job.find(s1.reload.current_job_id)
    assert legacy.jt_compile?
    assert legacy.wait?
    assert leased.reload.process?
  end

  test 'a change of the dial writes its audit row and nothing else breaks' do
    conf = GraderConfiguration.find_by!(key: 'judge.pool_share')
    assert_difference -> { AuditLog.where(auditable: conf).count }, 1 do
      conf.update!(value: '5')
    end
  end

  test 'a shadow job is never converted' do
    set 'judge.pool_share', '0'
    sub, ds = poolable_submission
    shadow = Job.add_grade_job(sub, ds, 0, envelope: JudgePool::EnvelopeStore.build(sub, ds, priority: 0), shadow: true)
    assert_equal({ converted: 0, failed: 0 }, JudgeRouting.reconcile!)
    assert shadow.reload.wait?
  end

  test 'convert_to_legacy! refuses a job that is not a waiting grade job' do
    sub, ds = poolable_submission
    legacy = Job.add_compiling_job(sub, ds, 0)
    refute JudgeRouting.convert_to_legacy!(legacy)
    set 'judge.pool_share', '100'
    job = sub.add_judge_job(ds)
    job.update_columns(status: Job.statuses[:process])
    refute JudgeRouting.convert_to_legacy!(job)
  end

  test 'value_warnings flags a share that is not 0 to 100' do
    conf = GraderConfiguration.find_by!(key: 'judge.pool_share')
    conf.value = '50'
    assert_empty conf.value_warnings
    %w[abc 101 -1].each do |v|
      conf.value = v
      assert_equal 1, conf.value_warnings.size, v
    end
    assert_empty GraderConfiguration.find_by!(key: 'judge.pool_languages').value_warnings
  end

  test 'a file missing from storage sends the submission to the legacy path' do
    set 'judge.pool_share', '100'
    sub, ds = poolable_submission
    BlobDigest.delete_all # a stored digest would be used without reading the file (and skip the stub)
    job = nil
    reads = 0
    BlobDigest.stub(:sha256_for, ->(_b) { reads += 1; raise ActiveStorage::FileNotFoundError }) do
      assert_nothing_raised { job = sub.add_judge_job(ds) }
    end
    assert_operator reads, :>, 0, 'the build read a file'
    assert job.jt_compile?
    assert_equal 0, Job.where(job_type: :grade).count
  end

  test 'a lock failure in the build is not swallowed' do
    set 'judge.pool_share', '100'
    sub, ds = poolable_submission
    JudgePool::EnvelopeStore.stub(:build, ->(*_a, **_k) { raise ActiveRecord::Deadlocked }) do
      assert_raises(ActiveRecord::Deadlocked) { sub.add_judge_job(ds) }
    end
  end

  def waiting_grade_job(other: false)
    set 'judge.pool_share', '100'
    sub, ds = poolable_submission(other: other)
    [sub, ds, sub.add_judge_job(ds)]
  end

  test 'convert_to_legacy! with the submission gone errors the job and returns true' do
    sub, _ds, job = waiting_grade_job
    job.update_columns(arg: 0)
    assert JudgeRouting.convert_to_legacy!(job)
    assert_equal 'submission no longer exists', job.reload.result
    assert job.error?
  end

  test 'convert_to_legacy! with the dataset gone uses the live dataset' do
    sub, ds, job = waiting_grade_job
    job.update_columns(dataset_id: 0)
    assert JudgeRouting.convert_to_legacy!(job)
    assert Job.find(sub.reload.current_job_id).jt_compile?
  end

  test 'convert_to_legacy! with no dataset at all errors the job and shows the student a grading error' do
    sub, _ds, job = waiting_grade_job
    job.update_columns(dataset_id: 0)
    sub.problem.update_columns(live_dataset_id: nil)
    assert JudgeRouting.convert_to_legacy!(job)
    assert_equal 'no dataset to grade against', job.reload.result
    assert_equal job.id, sub.reload.current_job_id
    assert_equal 'grader_error', sub.status, 'not left `submitted` forever'
    assert_equal JudgeRouting::NO_DATASET_FOR_USER, sub.grader_comment
    ev = JudgeJobEvent.where(job_id: job.id, event_type: 'converted').sole
    assert_equal({ 'reason' => 'dial', 'result' => 'no dataset to grade against' }, ev.payload)
  end

  test 'every conversion is on the timeline with its reason: the dial, Send to legacy' do
    _s1, _d1, a = waiting_grade_job
    _s2, _d2, b = waiting_grade_job(other: true)
    GraderConfiguration.find_by!(key: 'judge.pool_share').update_columns(value: '0')
    JudgeRouting.reconcile!
    assert_equal({ 'reason' => 'dial' }, JudgeJobEvent.where(job_id: a.id, event_type: 'converted').sole.payload)
    _s3, _d3, c = waiting_grade_job(other: true)
    assert_equal 1, JudgeRouting.send_to_legacy!([c.id])
    assert_equal({ 'reason' => 'send_to_legacy' }, JudgeJobEvent.where(job_id: c.id, event_type: 'converted').sole.payload)
    assert b.reload.error?
  end

  test 'convert_to_legacy! reads the job it locks without its envelope' do
    _sub, _ds, job = waiting_grade_job
    sqls = []
    cb = ->(*, payload) { sqls << payload[:sql] if payload[:sql].include?('FOR UPDATE') }
    ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') { assert JudgeRouting.convert_to_legacy!(job) }
    lock = sqls.find { |q| q.include?('`jobs`') }
    assert lock, 'the job row is locked'
    refute_match(/envelope|`jobs`\.\*/, lock)
  end

  test 'send_to_legacy! from the console with nothing converted still leaves an audit row on the first job looked at' do
    _sub, _ds, job = waiting_grade_job
    JudgeRouting.stub(:convert_to_legacy!, ->(*_a, **_k) { raise 'boom' }) do
      assert_difference -> { AuditLog.where(action: 'send_to_legacy').count }, 1 do
        assert_equal 0, JudgeRouting.send_to_legacy!([9_999_999_999, job.id]) # the first id has no row
      end
    end
    row = AuditLog.where(action: 'send_to_legacy').order(:id).last
    assert_equal [job.class.name, job.id], [row.auditable_type, row.auditable_id]
    assert_equal [nil, 1], row.object_changes['failed_count']
  end

  test 'a share is one or two digits or 100; anything else is 0, and the settings page warns about exactly those' do
    { '07' => 7, ' 50 ' => 50, '100' => 100, '0' => 0 }.each do |raw, n|
      assert_equal n, JudgeRouting.share(raw), raw
      assert JudgeRouting.valid_share?(raw), raw
    end
    conf = GraderConfiguration.find_by!(key: 'judge.pool_share')
    ['007', '+5', '1_0', '5.0', '101', '-1', '', nil].each do |raw|
      assert_equal 0, JudgeRouting.share(raw), raw.inspect
      conf.value = raw
      assert_equal 1, conf.value_warnings.size, "#{raw.inspect} reads as 0, so the page warns"
    end
  end

  test 'convert_to_legacy! refuses a shadow job and takes a locked one' do
    sub, ds = poolable_submission
    set 'judge.pool_share', '100'
    shadow = Job.add_grade_job(sub, ds, 0, envelope: JudgePool::EnvelopeStore.build(sub, ds, priority: 0), shadow: true)
    refute JudgeRouting.convert_to_legacy!(shadow)
    refute JudgeRouting.convert_to_legacy!(shadow, locked: true)
    job = sub.add_judge_job(ds)
    Job.transaction do
      assert JudgeRouting.convert_to_legacy!(Job.lock.find(job.id), locked: true)
    end
    assert job.reload.error?
  end

  test 'reconcile! converts every waiting job' do
    set 'judge.pool_share', '100'
    subs = [poolable_submission.first, poolable_submission(other: true).first, poolable_submission(other: true).first]
    jobs = subs.map { |s| s.add_judge_job(s.problem.live_dataset) }
    GraderConfiguration.find_by!(key: 'judge.pool_share').update_columns(value: '0')
    assert_equal({ converted: 3, failed: 0 }, JudgeRouting.reconcile!)
    jobs.each { |j| assert j.reload.error? }
  end

  test 'reconcile! goes on after a job that fails' do
    set 'judge.pool_share', '100'
    subs = [poolable_submission.first, poolable_submission(other: true).first, poolable_submission(other: true).first]
    jobs = subs.map { |s| s.add_judge_job(s.problem.live_dataset) }
    GraderConfiguration.find_by!(key: 'judge.pool_share').update_columns(value: '0')
    real = JudgeRouting.method(:convert_to_legacy!)
    calls = 0
    JudgeRouting.stub(:convert_to_legacy!, ->(j, **k) { (calls += 1) == 2 ? raise('boom') : real.call(j, **k) }) do
      assert_equal({ converted: 2, failed: 1 }, JudgeRouting.reconcile!)
    end
    assert_equal 2, jobs.count { |j| j.reload.error? }
  end

  test 'saving another key does not reconcile; a failing reconcile does not break saving the dial' do
    called = false
    JudgeRouting.stub(:reconcile!, -> { called = true }) do
      GraderConfiguration.find_by!(key: 'ui.show_score').update!(value: 'false')
    end
    refute called
    JudgeRouting.stub(:reconcile!, -> { raise 'queue down' }) do
      assert_nothing_raised { GraderConfiguration.find_by!(key: 'judge.pool_share').update!(value: '7') }
    end
    assert_equal '7', GraderConfiguration.find_by!(key: 'judge.pool_share').value
  end
end
