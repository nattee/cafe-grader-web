require 'test_helper'

# A real second connection: no transactional fixtures; every row it makes is removed.
class JudgePoolSweepConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    sub = submissions(:add1_by_admin)
    @sub = sub.dup
    @sub.number = (Submission.where(user_id: sub.user_id, problem_id: sub.problem_id).maximum(:number) || 0) + 1
    @sub.save!(validate: false)
    @job = Job.create!(job_type: :grade, status: :process, arg: @sub.id, dataset_id: sub.problem.live_dataset.id,
                       shadow: true, lease_expires_at: 1.hour.ago)
  end

  teardown do
    JudgeJobEvent.where(job_id: @job.id).delete_all
    Job.where(id: @job.id).delete_all
    Submission.where(id: @sub.id).delete_all
  end

  test 'a row another connection holds is skipped this minute and swept the next' do
    locked = Queue.new
    release = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Job.transaction do
          Job.lock.find(@job.id)
          locked << :ok
          release.pop
        end
      end
    end
    locked.pop
    first = JudgePool::Sweep.run!
    release << :go
    holder.join
    assert_equal 0, first[:requeued]
    assert Job.find(@job.id).process?
    assert_equal 1, JudgePool::Sweep.run![:requeued]
    assert Job.find(@job.id).wait?
  end
end
