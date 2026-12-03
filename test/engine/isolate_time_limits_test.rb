require 'test_helper'

# How a sandboxed run is bounded in time (decided 2026-11-25, the CMS rule):
# the CPU limit judges and kills, the wall clock is a backstop for a program
# that waits, and a timed-out testcase stores the time that was judged.
class IsolateTimeLimitsTest < ActiveSupport::TestCase
  class Runner
    include IsolateRunner
    attr_reader :cmd

    def initialize
      @isolate_cmd = 'isolate'
      @box_id = 7
    end

    def judge_log(*) = nil
  end

  def command_for(**opts)
    captured = nil
    fake = lambda do |cmd|
      captured = cmd
      ['', '', nil]
    end
    Open3.stub(:capture3, fake) { Runner.new.run_isolate('/bin/true', meta: nil, **opts) }
    captured
  end

  test 'the wall clock allows twice the time limit plus a second' do
    assert_equal 3, IsolateRunner.wall_limit_for(1)
    assert_equal 2.0, IsolateRunner.wall_limit_for(0.5)
    assert_includes command_for(time_limit: 1.5), ' -w 4.0 '
  end

  # isolate counts --extra-time from zero, not from the limit (see
  # IsolateRunner.kill_point_for), so the value passed is limit + extra.
  test 'the CPU limit stops a runaway program a fixed, small time past the limit' do
    cmd = command_for(time_limit: 2)
    assert_includes cmd, '-t 2 '
    assert_includes cmd, ' -x 2.2 '
    assert_includes command_for(time_limit: 0.5), ' -x 0.7 '
    assert_operator IsolateRunner::EXTRA_TIME, :<=, 0.5
  end

  test 'the wall clock is always the looser of the two bounds' do
    [0.1, 0.5, 1, 2.5, 10, 60].each do |limit|
      assert_operator IsolateRunner.wall_limit_for(limit), :>, IsolateRunner.kill_point_for(limit),
                      "a computing program must reach the CPU kill point first (limit #{limit})"
    end
  end

  test 'python runs numpy on one thread whatever the core count of the host' do
    judge = Evaluator.new('test-worker', 7)
    opts = judge.builtin_isolate_options('python').split
    assert_includes opts, '--env=OPENBLAS_NUM_THREADS=1'
    assert_includes opts, '--env=OMP_NUM_THREADS=1'
  end

  def library_evaluator(sub, tc)
    envelope = CafeJudge::Envelope.new(EnvelopeBuilder.new(sub, tc.dataset, testcases: [tc]).build)
    CafeJudge::Evaluator.new(envelope: envelope, host: LegacyHost.config, workspace: CafeJudge::Workspace.new(testcases: {}),
                             box_id: 7)
  end

  # The verdict of a run isolate stopped (CafeJudge::Evaluator#evaluate),
  # written as the evaluate job writes it; returns the Evaluation row.
  def stored_time_for(meta)
    sub = submissions(:add1_by_admin)
    tc = testcases(:tc_add_1)
    result = library_evaluator(sub, tc).evaluate(tc, meta, '')
    ActiveRecordSink.new(sub, dataset: tc.dataset).testcase(result)
    e = Evaluation.find_by!(submission: sub, testcase: tc)
    assert_equal 'time_limit', e.result
    e
  end

  test 'a CPU timeout stores the CPU time, not the wall clock of a busy host' do
    meta = {'status' => 'TO', 'message' => 'Time limit exceeded', 'time' => 1.107.to_d, 'time-wall' => 2.6.to_d, 'max-rss' => 100}
    e = stored_time_for(meta)
    assert_equal 1107, e.time
    assert_nil e.result_text
  end

  test 'a wall-clock timeout stores the wall clock: a waiting program used almost no CPU' do
    meta = {'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => 0.003.to_d, 'time-wall' => 3.1.to_d, 'max-rss' => 100}
    e = stored_time_for(meta)
    assert_equal 3100, e.time
    assert_match(/wall clock/, e.result_text)
  end

  test 'a CPU timeout is told apart from a wall-clock one by the message of isolate' do
    ev = library_evaluator(submissions(:add1_by_admin), testcases(:tc_add_1))
    assert_not ev.wall_clock_timeout?('status' => 'TO', 'message' => 'Time limit exceeded')
    assert ev.wall_clock_timeout?('status' => 'TO', 'message' => 'Time limit exceeded (wall clock)')
    assert_not ev.wall_clock_timeout?('status' => 'TO')
  end
end
