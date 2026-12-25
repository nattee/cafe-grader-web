require 'test_helper'

class JudgeTaskRunTest < ActiveSupport::TestCase
  test 'record stores the time and the result; a raising block records nothing' do
    assert_equal({ requeued: 0 }, JudgeTaskRun.record('t') { { requeued: 0 } })
    assert_in_delta Time.current, JudgeTaskRun.last_run('t'), 2
    assert_equal({ 'requeued' => 0 }, JudgeTaskRun.find_by(name: 't').last_result)
    travel 1.minute do
      assert_raises(RuntimeError) { JudgeTaskRun.record('t') { raise 'x' } }
      assert_in_delta 1.minute.ago, JudgeTaskRun.last_run('t'), 2
    end
  end

  test 'a second record of the same name updates the one row; a non-hash value stores no result' do
    JudgeTaskRun.record('t') { { a: 1 } }
    assert_equal 7, JudgeTaskRun.record('t') { 7 }
    assert_equal 1, JudgeTaskRun.where(name: 't').count
    assert_nil JudgeTaskRun.find_by(name: 't').last_result
  end

  test 'the name is unique at the database' do
    JudgeTaskRun.create!(name: 'u', last_run_at: Time.current)
    assert_raises(ActiveRecord::RecordNotUnique) { JudgeTaskRun.create!(name: 'u', last_run_at: Time.current) }
  end

  test 'with the table missing the block still runs and returns its value' do
    JudgeTaskRun.stub(:table_present?, false) do
      assert_equal 5, JudgeTaskRun.record('t') { 5 }
      assert_nil JudgeTaskRun.last_run('t')
    end
    assert_nil JudgeTaskRun.last_run('t')
  end

  test 'a failing upsert never breaks the wrapped block' do
    boom = ->(*_a, **_k) { raise ActiveRecord::StatementInvalid, 'boom' }
    JudgeTaskRun.stub(:upsert, boom) do
      assert_equal({ ok: 1 }, JudgeTaskRun.record('t') { { ok: 1 } })
    end
  end

  test 'config/recurring.yml wraps both commands and leaves the reclaim schedule alone' do
    prod = YAML.load_file(Rails.root.join('config/recurring.yml')).fetch('production')
    sweep = prod.fetch('judge_lease_sweep')
    reclaim = prod.fetch('grader_job_reclaim')
    assert_equal 'every minute', sweep['schedule']
    assert_equal 'every 10 minutes', reclaim['schedule'] # as at the base revision
    { 'judge_lease_sweep' => sweep, 'grader_job_reclaim' => reclaim }.each do |name, task|
      assert_includes task['command'], "JudgeTaskRun.record('#{name}')"
      assert_nothing_raised { RubyVM::InstructionSequence.compile(task['command']) }
    end
    assert_includes sweep['command'], 'JudgePool::Sweep.run!'
    assert_includes reclaim['command'], 'Job.reclaim_orphaned!(older_than: 30.minutes)'
  end

  test 'the sweep command of config/recurring.yml runs as written and records its run' do
    command = YAML.load_file(Rails.root.join('config/recurring.yml')).dig('production', 'judge_lease_sweep', 'command')
    JudgeTaskRun.where(name: 'judge_lease_sweep').delete_all
    result = eval(command) # rubocop:disable Security/Eval -- the file's own command, as Solid Queue runs it
    assert_kind_of Hash, result
    assert_includes result.keys, :unrouted
    assert_in_delta Time.current.to_f, JudgeTaskRun.last_run('judge_lease_sweep').to_f, 5
  end
end
