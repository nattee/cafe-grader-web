require 'test_helper'

class JudgeJobEventTest < ActiveSupport::TestCase
  def gp = @gp ||= GraderProcess.create!(worker_id: 1, box_id: 3, enabled: true)

  test 'the legacy claim and report are on the timeline' do
    Job.delete_all
    sub = submissions(:add1_by_admin)
    j = sub.add_judge_job(datasets(:ds_add), 0, route: :legacy)
    gp = self.gp
    got = Job.take_oldest_waiting_job(gp)
    got.report(EngineResponse::Result.success)
    events = JudgeJobEvent.where(job_id: j.id).order(:id)
    assert_equal %w[claimed completed], events.pluck(:event_type)
    assert_equal({ 'grader_process_id' => gp.id, 'box_id' => gp.box_id, 'worker_id' => gp.worker_id }, events.first.payload)
    assert_equal 'success', events.last.payload['status']
  end

  test 'append never raises and a missing table writes nothing' do
    JudgeJobEvent.stub(:table_present?, false) { assert_nil JudgeJobEvent.append(jobs(:job_waiting), type: 'claimed') }
    JudgeJobEvent.stub(:create!, ->(*) { raise ActiveRecord::StatementInvalid, 'boom' }) do
      assert_nil JudgeJobEvent.append(jobs(:job_waiting), type: 'claimed')
    end
  end

  test 'a duplicate (job, attempt, seq) is nil and the index refuses it' do
    j = jobs(:job_waiting)
    assert JudgeJobEvent.append(j, type: 'note', seq: 1)
    assert_nil JudgeJobEvent.append(j, type: 'note', seq: 1)
    assert_raises(ActiveRecord::RecordNotUnique) { JudgeJobEvent.append!(j, type: 'note', seq: 1) }
    # server-written events have no seq and never collide
    assert JudgeJobEvent.append(j, type: 'claimed')
    assert JudgeJobEvent.append(j, type: 'claimed')
  end

  test 'with no table the legacy claim, report and clean run and write no event' do
    Job.delete_all
    sub = submissions(:add1_by_admin)
    j = sub.add_judge_job(datasets(:ds_add), 0, route: :legacy)
    JudgeJobEvent.stub(:table_present?, false) do
      got = Job.take_oldest_waiting_job(gp)
      assert_equal j.id, got.id
      assert got.report(EngineResponse::Result.success)
      got.update_columns(updated_at: 2.days.ago)
      assert_equal 1, Job.clean_old_job
    end
    assert_equal 0, JudgeJobEvent.where(job_id: j.id).count
  end

  test 'a timeline write that raises cannot break the legacy claim or report' do
    Job.delete_all
    sub = submissions(:add1_by_admin)
    j = sub.add_judge_job(datasets(:ds_add), 0, route: :legacy)
    JudgeJobEvent.stub(:create!, ->(*) { raise ActiveRecord::StatementInvalid, 'boom' }) do
      got = Job.take_oldest_waiting_job(gp)
      assert_equal j.id, got.id
      assert got.process?
      assert got.report(EngineResponse::Result.success)
    end
    assert j.reload.success?
    assert_equal 0, JudgeJobEvent.where(job_id: j.id).count
  end

  test 'clean_old_job and Clear All take the events with the jobs' do
    j = jobs(:job_error)
    keep = jobs(:job_waiting)
    JudgeJobEvent.append(j, type: 'completed')
    JudgeJobEvent.append(keep, type: 'claimed')
    j.update_columns(updated_at: 31.days.ago)
    Job.clean_old_job
    assert_empty JudgeJobEvent.where(job_id: j.id)
    assert_equal 1, JudgeJobEvent.where(job_id: keep.id).count

    e = Job.create!(job_type: :compile, arg: 1, status: :error)
    JudgeJobEvent.append(e, type: 'completed')
    assert_equal Job.where(status: :error).count, JudgeJobEvent.delete_jobs_with_events(Job.where(status: :error))
    assert_empty JudgeJobEvent.where(job_id: e.id)
    assert_equal 1, JudgeJobEvent.where(job_id: keep.id).count
  end

  # Cost of the timeline on a legacy chain: a compile job, N evaluate jobs and a
  # score job, each claimed and reported once, so 2 x (N + 2) inserts.
  test 'a legacy chain of N testcases costs 2 x (N + 2) timeline inserts' do
    Job.delete_all
    n = 14
    sub = submissions(:add1_by_admin)
    Job.create!(job_type: :compile, arg: sub.id)
    n.times { Job.create!(job_type: :evaluate, arg: sub.id) }
    Job.create!(job_type: :score, arg: sub.id)
    inserts = 0
    counter = ->(*, payload) { inserts += 1 if payload[:sql].start_with?('INSERT INTO `judge_job_events`') }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') do
      while (job = Job.take_oldest_waiting_job(gp))
        job.report(EngineResponse::Result.success)
      end
    end
    assert_equal 2 * (n + 2), inserts
  end

  test 'Clear All keeps a job that was put back in the queue after its id was read, and its events' do
    Job.where(status: :error).delete_all
    retried = Job.create!(job_type: :compile, arg: 1, status: :error)
    other = Job.create!(job_type: :compile, arg: 2, status: :error)
    [retried, other].each { |j| JudgeJobEvent.append(j, type: 'completed') }
    done = false
    # a Retry that lands between the read of the ids and the DELETE
    cb = lambda do |*, payload|
      next if done || !payload[:sql].match?(/\ASELECT `jobs`.`id` FROM `jobs`/)
      done = true
      Job.where(id: retried.id).update_all(status: Job.statuses[:wait])
    end
    n = ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') do
      JudgeJobEvent.delete_jobs_with_events(Job.where(status: :error))
    end
    assert done
    assert_equal 1, n
    assert retried.reload.wait?
    assert_equal 1, JudgeJobEvent.where(job_id: retried.id).count, 'its timeline stays with it'
    refute Job.exists?(other.id)
    assert_empty JudgeJobEvent.where(job_id: other.id)
  end

  test 'delete_jobs_with_events reads each batch of ids once' do
    Job.where(status: :error).delete_all
    3.times { |i| Job.create!(job_type: :compile, arg: i, status: :error) }
    reads = []
    cb = ->(*, payload) { reads << payload[:sql] if payload[:sql].match?(/\ASELECT `jobs`.`id`/) }
    ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') do
      assert_equal 3, JudgeJobEvent.delete_jobs_with_events(Job.where(status: :error), batch: 2)
    end
    assert_equal 2, reads.size, reads.join("\n")
  end

  test 'clean_old_job deletes the old events of jobs that are gone, and only those' do
    live = jobs(:job_waiting)
    JudgeJobEvent.append(live, type: 'claimed', at: 3.days.ago)
    gone_id = Job.maximum(:id) + 1_000
    old_orphan = JudgeJobEvent.create!(job_id: gone_id, attempt: 0, event_type: 'claimed', at: 3.days.ago)
    young_orphan = JudgeJobEvent.create!(job_id: gone_id, attempt: 0, event_type: 'completed', at: 1.hour.ago)
    Job.clean_old_job
    refute JudgeJobEvent.exists?(old_orphan.id)
    assert JudgeJobEvent.exists?(young_orphan.id), 'kept for two days'
    assert_equal 1, JudgeJobEvent.where(job_id: live.id).count
  end

  test 'the orphan sweep stops at the first batch with nothing old enough' do
    gone_id = Job.maximum(:id) + 1_000
    3.times { JudgeJobEvent.create!(job_id: gone_id, attempt: 0, event_type: 'note', at: 1.hour.ago) }
    reads = 0
    cb = ->(*, payload) { reads += 1 if payload[:sql].include?('FROM `judge_job_events`') && payload[:sql].start_with?('SELECT') }
    ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') do
      assert_equal 0, JudgeJobEvent.delete_orphans(batch: 2)
    end
    assert_operator reads, :<=, JudgeJobEvent.count.fdiv(2).ceil
  end

  test 'on a database without the pool columns the legacy append asks nothing about the table' do
    JudgeJobEvent.stub(:table_present?, -> { flunk 'looked the table up' }) do
      Job.stub(:pool_schema?, false) { assert_nil JudgeJobEvent.append(jobs(:job_waiting), type: 'claimed') }
    end
  end

  test 'one memo rule for the optional tables: a yes is remembered, a no is asked again' do
    probe = Class.new(ApplicationRecord) do
      self.table_name = 'judge_task_runs'
      include OptionalTable
      def self.name = 'OptionalTableProbe'
    end
    conn = probe.connection
    conn.stub(:data_source_exists?, false) { refute probe.table_present? }
    assert probe.table_present?, 'a no was not remembered'
    conn.stub(:data_source_exists?, false) { assert probe.table_present?, 'a yes is remembered' }
    conn.stub(:data_source_exists?, ->(*) { raise ActiveRecord::ConnectionNotEstablished }) do
      fresh = Class.new(ApplicationRecord) { self.table_name = 'judge_task_runs'; include OptionalTable; def self.name = 'OptionalTableProbe2' }
      refute fresh.table_present?, 'a failed lookup is a no'
    end
    [JudgeJobEvent, ShadowGrading, JudgeTaskRun].each { |m| assert_includes m.ancestors, OptionalTable, m.name }
  end
end
