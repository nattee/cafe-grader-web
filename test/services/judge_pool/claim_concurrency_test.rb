require 'test_helper'

# Real connections racing: no transactional fixtures, and every row it makes is
# removed afterwards (it attaches no file: nothing would clean those up).
class JudgePoolClaimConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    # No attachments here: without the transaction nothing would roll them back.
    @sub = submissions(:add1_by_admin)
    @ds = @sub.problem.live_dataset
    @env = { 'job' => { 'requires' => [] }, 'language' => { 'compile_wall_s' => 10 },
             'dataset' => { 'wall_limit_s' => 1.0, 'testcases' => [] } }
    @workers = 2.times.map { |i| JudgeWorker.issue!(name: "race#{i}-#{SecureRandom.hex(3)}", created_by: users(:admin))[0] }
    # one job per submission (a job must be its submission's current generation)
    @subs = []
    @jobs = 10.times.map do
      sub = @sub.dup
      sub.number = (Submission.where(user_id: sub.user_id, problem_id: sub.problem_id).maximum(:number) || 0) + 1
      sub.save!(validate: false)
      @subs << sub
      Job.add_grade_job(sub, @ds, 0, envelope: @env.deep_dup).tap do |j|
        j.update_columns(requires: [])
        sub.update_columns(current_job_id: j.id)
      end
    end
  end

  teardown do
    JudgeJobEvent.where(job_id: @jobs.map(&:id)).delete_all # a claim writes its `claimed` event
    Job.where(id: @jobs.map(&:id)).delete_all
    Submission.where(id: @subs.map(&:id)).delete_all
    JudgeWorker.where(id: @workers.map(&:id)).delete_all
    AuditLog.where(auditable_type: 'JudgeWorker', auditable_id: @workers.map(&:id)).delete_all
  end

  test 'two claims on real connections, smoke (the proof of the race is the take-after-change test)' do
    start = Queue.new
    threads = @workers.map do |w|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          start.pop
          JudgePool::Claim.new(w, max: 10, capabilities: []).call.map(&:id)
        end
      end
    end
    2.times { start << :go }
    ids = threads.flat_map(&:value)
    assert_equal ids.uniq.size, ids.size
    assert_equal 10, ids.size
    assert_equal 10, Job.where(id: @jobs.map(&:id), status: Job.statuses[:process]).count
  end

  test 'a row another connection holds locked is skipped, not waited for' do
    held = @jobs.first
    locked = Queue.new
    release = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Job.transaction do
          Job.lock.find(held.id)
          locked << :ok
          release.pop
        end
      end
    end
    locked.pop
    got = JudgePool::Claim.new(@workers[0], max: 1, capabilities: []).take(held.id)
    release << :go
    holder.join
    assert_nil got
    assert Job.find(held.id).wait?
  end
end
