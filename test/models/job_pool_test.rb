require "test_helper"

# The `grade` job kind and the pool columns (judge worker pool, phase 1): the
# legacy claim, reclaim and chain check must leave grade rows alone.
class JobPoolTest < ActiveSupport::TestCase
  setup { @gp = GraderProcess.create!(worker_id: 1, box_id: 3, enabled: true) }

  def grade_job(submission, shadow: false)
    envelope = {'job' => {'requires' => {'languages' => ['c']}}}
    Job.add_grade_job(submission, datasets(:ds_add), 0, envelope: envelope, shadow: shadow)
  end

  test 'a legacy box never takes a grade job, whatever its filter' do
    Job.delete_all
    g = grade_job(submissions(:add1_by_admin))
    assert_nil Job.take_oldest_waiting_job(@gp)
    assert_nil Job.take_oldest_waiting_job(@gp, Job.job_types.keys)
    assert_nil Job.take_oldest_waiting_job(@gp, ['grade'])
    refute Job.has_waiting_job
    assert g.reload.wait?
  end

  test 'reclaim leaves a grade job in process alone' do
    g = grade_job(submissions(:add1_by_admin))
    g.update_columns(status: Job.statuses[:process], updated_at: 2.hours.ago)
    Job.reclaim_orphaned!(older_than: 30.minutes)
    assert g.reload.process?
  end

  test 'add_grade_job stores the envelope, requires and an empty exclusion list' do
    g = grade_job(submissions(:add1_by_admin))
    g.reload
    assert g.jt_grade?
    assert_equal datasets(:ds_add).id, g.dataset_id
    assert_equal({'languages' => ['c']}, g.requires)
    assert_equal [], g.excluded_worker_ids
    assert_equal 0, g.attempts
    refute g.shadow
  end

  test 'a non-shadow grade row starts a chain; a shadow row does not' do
    sub = submissions(:add1_by_admin)
    compile = sub.add_judge_job(datasets(:ds_add))
    shadow = grade_job(sub, shadow: true)
    assert_nil shadow.chain_id
    assert Job.chain_current?(sub.id, compile.chain_id), 'a later shadow row must not overtake the live chain'
    live = grade_job(sub)
    assert_equal live.id, live.chain_id
    refute Job.chain_current?(sub.id, compile.chain_id)
  end

  test 'add_judge_job records the current generation' do
    sub = submissions(:add1_by_admin)
    job = sub.add_judge_job(datasets(:ds_add))
    assert_equal job.id, sub.reload.current_job_id
    assert job.jt_compile?
  end

  test 'retry: a grade row is retryable only while it is the current generation' do
    sub = submissions(:add1_by_admin)
    old = grade_job(sub)
    old.update_columns(status: Job.statuses[:error], attempts: 3, excluded_worker_ids: [5])
    sub.update_columns(current_job_id: old.id, status: Submission.statuses[:grader_error])
    assert_equal [[old], []], Job.split_retryable([old])
    sub.update_columns(current_job_id: old.id + 1)
    assert_equal [[], [old]], Job.split_retryable([old])
  end

  test 'on a database without the pool columns the legacy code is unchanged' do
    Job.stub(:pool_schema?, false) do
      sub = submissions(:add1_by_admin)
      job = nil
      assert_nothing_raised { job = sub.add_judge_job(datasets(:ds_add)) }
      assert job.jt_compile?
      assert_nil sub.reload.current_job_id, 'without the columns current_job_id is not written'
      refute_match(/shadow/, Job.chain_id_expression.to_sql)
      assert_nothing_raised do
        Job.has_waiting_job
        Job.take_oldest_waiting_job(@gp)
        Job.reclaim_orphaned!(older_than: 0.seconds)
        Job.split_retryable(Job.where(status: :error).select(:id, :arg, :job_type, :parent_job_id).to_a)
        Job.newest_chain_ids([sub.id])
        Job.supersede!(sub)
      end
    end
  end
end
