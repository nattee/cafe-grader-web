require 'test_helper'
require 'support/judge_pool_helpers'

class JudgePoolHealthTest < ActiveSupport::TestCase
  include JudgePoolHelpers

  def worker(name, **cols)
    w, = JudgeWorker.issue!(name: name, created_by: users(:admin))
    w.update_columns(cols) if cols.any?
    w
  end

  def grade_job(status: :wait, requires: [], created: 10.minutes.ago, dataset_id: nil)
    sub, ds = poolable_submission
    Job.create!(job_type: :grade, status: status, arg: sub.id, dataset_id: dataset_id || ds.id, requires: requires,
                attempts: 0, spent_attempts: 0, envelope: { 'job' => {} }, created_at: created)
  end

  def keys(now = Time.current) = JudgePool::Health.lines(now: now).map(&:key)

  def record_sweep(at) = JudgeTaskRun.upsert({ name: 'judge_lease_sweep', last_run_at: at })

  test 'no worker and no grade job gives only the ok line' do
    lines = JudgePool::Health.lines
    assert_equal [:ok], lines.map(&:key)
    assert_equal :ok, lines.first.level
    assert_equal 'Judge pool: nothing needs attention', lines.first.text
  end

  test 'the sweep line is red when the last run is 6 minutes old and not at 4' do
    worker('w1')
    now = Time.current
    record_sweep(now - 4.minutes)
    refute_includes keys(now), :sweep
    record_sweep(now - 6.minutes)
    line = JudgePool::Health.lines(now: now).find { |l| l.key == :sweep }
    assert_equal :red, line.level
    assert_match(/The lease sweep last ran 6 min ago\. Is a Solid Queue worker running on this host\?/, line.text)
  end

  test 'the sweep line says never when no run is recorded, and only when there is something to sweep' do
    assert_not_includes keys, :sweep # no worker, no job
    worker('w1')
    line = JudgePool::Health.lines.find { |l| l.key == :sweep }
    assert_match(/last ran never/, line.text)
  end

  test 'a pending grade job alone makes a missing sweep red' do
    grade_job(status: :process)
    assert_includes keys, :sweep
  end

  test 'the reclaim line is red over 30 minutes, not under, and not when never run' do
    now = Time.current
    JudgeTaskRun.upsert({ name: 'grader_job_reclaim', last_run_at: now - 29.minutes })
    refute_includes keys(now), :reclaim
    JudgeTaskRun.upsert({ name: 'grader_job_reclaim', last_run_at: now - 31.minutes })
    line = JudgePool::Health.lines(now: now).find { |l| l.key == :reclaim }
    assert_equal 'The legacy job reclaim last ran 31 min ago.', line.text
    JudgeTaskRun.where(name: 'grader_job_reclaim').delete_all
    refute_includes keys(now), :reclaim
  end

  test 'no_worker: waiting grade jobs and nobody connected' do
    worker('w1', last_heartbeat: 5.minutes.ago)
    grade_job
    grade_job
    line = JudgePool::Health.lines.find { |l| l.key == :no_worker }
    assert_equal '2 grade jobs are waiting and no judge worker is connected.', line.text
  end

  test 'no_worker is not shown with a live worker or with no waiting job' do
    w = worker('w1', last_heartbeat: 5.minutes.ago)
    refute_includes keys, :no_worker # nothing waits
    grade_job
    w.update_columns(last_heartbeat: 10.seconds.ago)
    refute_includes keys, :no_worker
  end

  test 'unclaimable: one line per group of requirements, with the job ids' do
    worker('w1', last_heartbeat: 5.seconds.ago, capabilities: %w[lang:cpp])
    a = grade_job(requires: %w[lang:java])
    b = grade_job(requires: %w[lang:java])
    grade_job(requires: %w[lang:cpp])
    grade_job(requires: %w[lang:rust], created: 1.minute.ago) # too young
    lines = JudgePool::Health.lines.select { |l| l.key == :unclaimable }
    assert_equal 1, lines.size
    assert_equal '2 jobs need lang:java and no connected worker has it.', lines.first.text
    assert_equal [a.id, b.id], lines.first.detail[:job_ids]
  end

  test 'net_gate: a live worker without net whose last failure is net_gate_missing' do
    worker('gated', last_heartbeat: 5.seconds.ago, capabilities: %w[lang:cpp], last_failure: { 'class' => 'net_gate_missing' })
    worker('fine', last_heartbeat: 5.seconds.ago, capabilities: %w[lang:cpp net], last_failure: { 'class' => 'net_gate_missing' })
    worker('stale', last_heartbeat: 1.hour.ago, capabilities: [], last_failure: { 'class' => 'net_gate_missing' })
    lines = JudgePool::Health.lines.select { |l| l.key == :net_gate }
    assert_equal ['gated lost its network gate.'], lines.map(&:text)
  end

  test 'quarantine: the count of datasets held out' do
    refute_includes keys, :quarantine
    datasets(:ds_add).update_columns(judge_quarantined_at: Time.current, judge_quarantine_reason: 'x')
    line = JudgePool::Health.lines.find { |l| l.key == :quarantine }
    assert_equal :amber, line.level # its card lists each dataset with Release
    assert_equal '1 dataset is held out of the pool.', line.text
  end

  test 'a bounded number of queries that does not grow with the workers, and no envelope column is read' do
    count = lambda do
      sqls = []
      cb = ->(*, payload) { sqls << payload[:sql] unless payload[:name] == 'SCHEMA' }
      ActiveSupport::Notifications.subscribed(cb, 'sql.active_record') do
        card = JudgePool::Health.card
        JudgePool::Health.lines(workers: card.workers)
      end
      sqls
    end
    grade_job(requires: %w[lang:java])
    none = count.call
    worker('single', last_heartbeat: 5.seconds.ago, capabilities: %w[lang:cpp])
    one = count.call
    19.times { |i| worker("bulk#{i}", last_heartbeat: 5.seconds.ago, capabilities: %w[lang:cpp]) }
    many = count.call
    puts "HEALTH QUERIES with 0 workers: #{none.size}, 1: #{one.size}, 20: #{many.size}" if ENV['SHOW_QUERY_COUNTS']
    assert_operator many.size, :<=, 12
    assert_equal one.size, many.size, 'the number of queries does not depend on the number of workers'
    assert_empty (none + one + many).grep(/envelope/)
  end
end
