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

  test 'the legacy pick forces the status-priority index, whatever other index matches' do
    assert ActiveRecord::Base.connection.index_name_exists?(:jobs, Job::LEGACY_PICK_INDEX)
    sql = Job.legacy_pick.to_sql
    assert_includes sql, "FROM `jobs` FORCE INDEX (#{Job::LEGACY_PICK_INDEX})"
    assert_includes sql, 'ORDER BY priority DESC, id ASC'
    assert_includes sql, 'FOR UPDATE SKIP LOCKED'
    assert_includes sql, "`jobs`.`job_type` IN (#{Job::LEGACY_TYPES.map { |t| Job.job_types[t] }.join(', ')})"
    # MySQL takes the hint: the named index, read in its own order (no sort)
    plan = ActiveRecord::Base.connection.select_all("EXPLAIN #{Job.legacy_pick(%w[compile]).limit(1).to_sql}").to_a.first
    assert_equal Job::LEGACY_PICK_INDEX, plan['key']
    refute_match(/filesort/, plan['Extra'].to_s)
  end

  test 'without the index the legacy pick reads the table without a hint' do
    Job.stub(:legacy_pick_index?, false) do
      refute_match(/FORCE INDEX/, Job.legacy_pick.to_sql)
      Job.delete_all
      job = Job.create!(job_type: :compile, arg: submissions(:add1_by_admin).id)
      assert_equal job, Job.take_oldest_waiting_job(@gp)
    end
  end

  test 'the legacy pick takes the highest priority, then the oldest, through the hint' do
    Job.delete_all
    sub = submissions(:add1_by_admin)
    low = Job.create!(job_type: :compile, arg: sub.id, priority: 0)
    high = Job.create!(job_type: :evaluate, arg: sub.id, priority: 5)
    grade_job(sub).update_columns(priority: 9) # never the legacy path's
    assert_equal high, Job.take_oldest_waiting_job(@gp)
    assert_equal low, Job.take_oldest_waiting_job(@gp)
    assert_nil Job.take_oldest_waiting_job(@gp)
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

  # Every table and column the pool adds. On this (migrated) test database an
  # INSERT that ActiveRecord writes from the schema names them too; on an
  # unmigrated database it would not, so INSERTs are left out of the check.
  POOL_NAMES = /`(judge_workers|blob_digests|judge_job_events|judge_task_runs|shadow_gradings)`|`jobs`\.`(judge_worker_id|lease_token|lease_expires_at|deadline_at|attempts|shadow|envelope|requires|dataset_id|excluded_worker_ids|resnapshot_of_id|spent_attempts)`|`submissions`\.`current_job_id`|`datasets`\.`judge_quarantine(d_at|_reason)`/

  test 'on a database without the pool columns the legacy code is unchanged and names no pool table or column' do
    sqls = []
    cb = ->(*, payload) { sqls << payload[:sql] unless payload[:name] == 'SCHEMA' || payload[:sql].start_with?('INSERT') }
    Job.stub(:pool_schema?, false) do
      JudgeJobEvent.stub(:table_present?, false) do
        ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') do
          sub = submissions(:add1_by_admin)
          job = nil
          assert_nothing_raised { job = sub.add_judge_job(datasets(:ds_add)) }
          assert job.jt_compile?
          assert_nil sub.reload.current_job_id, 'without the columns current_job_id is not written'
          refute_match(/shadow/, Job.chain_id_expression.to_sql)
          assert_nothing_raised do
            Job.has_waiting_job
            got = Job.take_oldest_waiting_job(@gp)
            got&.report(EngineResponse::Result.success)
            Job.reclaim_orphaned!(older_than: 0.seconds)
            Job.split_retryable(Job.where(status: :error).select(:id, :arg, :job_type, :parent_job_id).to_a)
            Job.newest_chain_ids([sub.id])
            Job.supersede!(sub)
            Job.clean_old_job
          end
        end
      end
    end
    assert_operator sqls.size, :>, 10
    # the pattern does catch what the pool path writes
    assert_match POOL_NAMES, Job.where(shadow: false, job_type: :grade).to_sql
    assert_match POOL_NAMES, Submission.where(id: 1).select(:current_job_id).to_sql
    assert_match POOL_NAMES, JudgeJobEvent.where(job_id: 1).to_sql
    offending = sqls.grep(POOL_NAMES)
    assert_empty offending, offending.join("\n")
  end

  def errored_current_grade(sub)
    g = grade_job(sub)
    g.update_columns(status: Job.statuses[:error], attempts: 3, spent_attempts: 3, excluded_worker_ids: [5], lease_token: 'tok')
    sub.update_columns(current_job_id: g.id, status: Submission.statuses[:grader_error])
    g
  end

  test 'retry_from_error! resets the four fields of a current error grade job' do
    g = errored_current_grade(submissions(:add1_by_admin))
    assert g.retry_from_error!
    g.reload
    assert g.wait?
    assert_equal 0, g.spent_attempts
    assert_equal 3, g.attempts # the claims: they number the events and never go back
    assert_equal [], g.excluded_worker_ids
    assert_nil g.lease_token
  end

  test 'retry_from_error! clears what the failed attempt left: evaluations and the submission' do
    sub = submissions(:add1_by_admin)
    g = errored_current_grade(sub)
    tc = datasets(:ds_add).testcases.first
    Evaluation.where(submission_id: sub.id).delete_all
    Evaluation.create!(submission_id: sub.id, testcase_id: tc.id, result: :correct) # left by a scorer error
    sub.update_columns(points: 0, grader_comment: 'error text', graded_at: Time.current)
    assert g.retry_from_error!
    assert_empty Evaluation.where(submission_id: sub.id), 'they cannot count for the next attempt'
    sub.reload
    assert_equal 'submitted', sub.status
    assert_nil sub.points
    assert_nil sub.grader_comment
  end

  test 'the lease token is filtered from logs by its whole name; lease_expires_at is not' do
    f = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    out = f.filter('lease' => 'tok', 'lease_expires_at' => '2026-12-25', 'lease_token' => 'tok2',
                   'jobs' => [{ 'job_id' => 1, 'lease' => 'tok3' }])
    assert_equal '[FILTERED]', out['lease']
    assert_equal '2026-12-25', out['lease_expires_at']
    assert_equal '[FILTERED]', out['lease_token']
    assert_equal '[FILTERED]', out['jobs'][0]['lease']
  end

  test 'retry_from_error! changes nothing when the row is no longer an error' do
    g = errored_current_grade(submissions(:add1_by_admin))
    g.update_columns(status: Job.statuses[:wait])
    refute g.retry_from_error!
    assert_equal 3, g.reload.attempts
    assert_equal 'tok', g.lease_token
  end

  test 'retry_from_error! changes nothing when the generation has moved on' do
    sub = submissions(:add1_by_admin)
    g = errored_current_grade(sub)
    sub.update_columns(current_job_id: g.id + 1)
    refute g.retry_from_error!
    assert g.reload.error?
    assert_equal 3, g.attempts
  end

  test 'add_judge_job with no dataset raises and rolls everything back' do
    sub = submissions(:add1_by_admin)
    sub.update_columns(status: Submission.statuses[:done], points: 7)
    waiting = Job.create!(job_type: :compile, arg: sub.id)
    evals = sub.evaluations.count
    assert_raises(GraderError) { sub.add_judge_job(nil) }
    sub.reload
    assert_equal 'done', sub.status
    assert_equal 7, sub.points
    assert_equal evals, sub.evaluations.count
    assert waiting.reload.wait?
  end
end
