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

  test 'max_bytes keeps that much of each stream, reads the rest, and drops a character cut in two' do
    out, err, status, timed_out = CafeJudge::BoundedRun.call(
      ['sh', '-c', "printf 'ab\\342\\202\\254cd'; head -c 300000 /dev/zero | tr '\\0' e >&2"], timeout: 5, max_bytes: 4
    )
    assert_equal ['ab', Encoding::UTF_8, 'eeee', 0, false], [out, out.encoding, err, status.exitstatus, timed_out]
    out, = CafeJudge::BoundedRun.call(['printf', 'abc'], timeout: 5, max_bytes: 10)
    assert_equal ['abc', Encoding::UTF_8], [out, out.encoding]
  end

  test 'at the limit only a character cut in two is dropped, other bytes stay as they were' do
    cut = ->(bytes) { CafeJudge::BoundedRun.without_cut_character(bytes.b.force_encoding(Encoding::UTF_8)).b }
    euro = "\u20AC".b # 3 bytes
    assert_equal 'ab'.b, cut.call("ab#{euro[0, 2]}")
    assert_equal 'ab'.b, cut.call("ab#{euro[0, 1]}")
    assert_equal "ab#{euro}".b, cut.call("ab#{euro}"), 'a whole character stays'
    assert_equal "\xFFab".b, cut.call("\xFFab"), 'an invalid byte before the end stays'
    assert_equal "a\xFF".b, cut.call("a\xFF"), 'a byte that starts no character is not a cut one'
    assert_equal 'a'.b, cut.call("a#{"\u{1F600}".b[0, 3]}"), 'four-byte character cut after three'
  end
end
