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
end
