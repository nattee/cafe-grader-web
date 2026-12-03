require 'test_helper'

class CafeJudgeBoundedRunTest < ActiveSupport::TestCase
  def gone_or_zombie?(pid)
    File.read("/proc/#{pid}/stat").split[2] == 'Z'
  rescue Errno::ENOENT
    true
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  test 'a command that finishes in time returns its output and status' do
    out, err, status, timed_out = CafeJudge::BoundedRun.call(['sh', '-c', 'echo out; echo err >&2; exit 3'], timeout: 5)
    assert_equal "out\n", out
    assert_equal "err\n", err
    assert_equal 3, status.exitstatus
    assert_equal false, timed_out
  end

  test 'a command past the bound is killed with everything it forked' do
    started = now
    out, _err, status, timed_out = CafeJudge::BoundedRun.call(['sh', '-c', 'sleep 30 & echo $!; wait'], timeout: 1)

    assert timed_out
    assert_operator now - started, :<, 5
    assert_equal 'KILL', Signal.signame(status.termsig)
    grandchild = out.to_i
    assert_operator grandchild, :>, 0
    deadline = now + 2
    sleep 0.05 until gone_or_zombie?(grandchild) || now > deadline
    assert gone_or_zombie?(grandchild), 'the forked sleep must die with its process group'
  end

  test 'a child that exits but leaves a forked process holding the pipe is reported as timed out' do
    started = now
    _out, _err, status, timed_out = CafeJudge::BoundedRun.call(['sh', '-c', 'sleep 30 & exit 0'], timeout: 1)
    assert timed_out
    assert_operator now - started, :<, 5
    assert status
  end
end
