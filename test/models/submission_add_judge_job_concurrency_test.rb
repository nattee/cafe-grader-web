require 'test_helper'

# Two submits at the same moment, on real connections: no transactional
# fixtures, and every row made here is removed in teardown (no file is
# attached: nothing would clean it up).
#
# add_judge_job runs in one transaction. Under InnoDB REPEATABLE READ a range
# statement on a secondary index (an UPDATE or DELETE whose WHERE is not a
# primary-key or unique equality) takes next-key and gap locks that are held
# until the commit. Two fresh submissions share the gap at the end of
# index_jobs_on_arg, so if each transaction holds that gap, each job insert
# waits on the other's gap: a deadlock, a 500 for one student and a submission
# with no job. The barrier holds both transactions just before their job
# insert, which is the order that deadlocks.
class SubmissionAddJudgeJobConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @subs = []
    base = submissions(:add1_by_admin)
    @ds = base.problem.live_dataset
    2.times do
      sub = base.dup
      sub.number = (Submission.where(user_id: sub.user_id, problem_id: sub.problem_id).maximum(:number) || 0) + 1
      sub.save!(validate: false)
      @subs << sub
    end
  end

  teardown do
    ids = Array(@subs).map(&:id)
    job_ids = Job.where(arg: ids).pluck(:id)
    JudgeJobEvent.where(job_id: job_ids).delete_all if JudgeJobEvent.table_present?
    Job.where(id: job_ids).delete_all
    Evaluation.where(submission_id: ids).delete_all
    Submission.where(id: ids).delete_all
  end

  # Runs add_judge_job for each submission on its own thread and connection,
  # every thread waiting at the barrier inside the stubbed job insert.
  def race(stub_name)
    barrier = Concurrent::CyclicBarrier.new(@subs.size)
    original = Job.method(stub_name)
    errors = Queue.new
    Job.stub(stub_name, ->(*args, **kw) { barrier.wait(10); original.call(*args, **kw) }) do
      threads = @subs.map do |sub|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Submission.find(sub.id).add_judge_job(@ds, 0)
          rescue StandardError => e
            errors << e
            nil
          end
        end
      end
      threads.each(&:join)
    end
    errors.size.times.map { errors.pop }
  end

  test 'two submits at the same moment both get their job (no deadlock)' do
    errors = race(:add_grade_submission_job)
    assert_empty errors.map { |e| "#{e.class}: #{e.message.to_s.truncate(160)}" }
    @subs.each do |sub|
      sub.reload
      job = Job.where(arg: sub.id).sole
      assert job.jt_compile?
      assert job.wait?
      assert_equal 'submitted', sub.status
      assert_equal job.id, sub.current_job_id if Job.pool_schema?
    end
  end

  test 'two rejudges at the same moment both supersede their old job and get a new one' do
    tc = @ds.testcases.first
    old = @subs.map do |sub|
      Evaluation.create!(submission_id: sub.id, testcase_id: tc.id, result: :correct) if tc
      Job.create!(job_type: :compile, arg: sub.id, priority: 0, param: { dataset_id: @ds.id }.to_json)
    end
    errors = race(:add_grade_submission_job)
    assert_empty errors.map { |e| "#{e.class}: #{e.message.to_s.truncate(160)}" }
    old.each { |j| assert_equal [Job.statuses[:error], Job::SUPERSEDED_RESULT], Job.where(id: j.id).pick(:status, :result).then { |s, r| [Job.statuses[s], r] } }
    @subs.each do |sub|
      assert_equal 1, Job.where(arg: sub.id, status: Job.statuses[:wait]).count
      assert_equal 0, Evaluation.where(submission_id: sub.id).count
    end
  end

  test 'a deadlock on the outermost transaction is retried once' do
    sub = @subs.first
    sub.update_columns(status: Submission.statuses[:done], points: 50, grader_comment: 'PP', graded_at: Time.current)
    calls = 0
    original = Job.method(:add_grade_submission_job)
    raising = lambda do |*args|
      calls += 1
      raise ActiveRecord::Deadlocked, 'Deadlock found when trying to get lock' if calls == 1
      original.call(*args)
    end
    job = Job.stub(:add_grade_submission_job, raising) { Submission.find(sub.id).add_judge_job(@ds, 0) }
    assert_equal 2, calls
    sub.reload
    assert_equal [job.id], Job.where(arg: sub.id).pluck(:id)
    assert_equal 'submitted', sub.status # the reset written by the retry, not lost with the rollback
    assert_nil sub.points
    assert_nil sub.grader_comment
    assert_equal job.id, sub.current_job_id if Job.pool_schema?
  end

  test 'a second deadlock is raised' do
    sub = @subs.first
    calls = 0
    raising = lambda do |*_args|
      calls += 1
      raise ActiveRecord::Deadlocked, 'Deadlock found when trying to get lock'
    end
    Job.stub(:add_grade_submission_job, raising) do
      assert_raises(ActiveRecord::Deadlocked) { Submission.find(sub.id).add_judge_job(@ds, 0) }
    end
    assert_equal 2, calls
    assert_empty Job.where(arg: sub.id).pluck(:id)
  end

  test 'inside an outer transaction a deadlock is never retried' do
    sub = @subs.first
    calls = 0
    raising = lambda do |*_args|
      calls += 1
      raise ActiveRecord::Deadlocked, 'Deadlock found when trying to get lock'
    end
    Job.stub(:add_grade_submission_job, raising) do
      assert_raises(ActiveRecord::Deadlocked) do
        Submission.transaction { Submission.find(sub.id).add_judge_job(@ds, 0) }
      end
    end
    assert_equal 1, calls
  end
end
