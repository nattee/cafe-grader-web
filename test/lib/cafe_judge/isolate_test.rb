require 'test_helper'
require 'tmpdir'

class CafeJudgeIsolateTest < ActiveSupport::TestCase
  Isolate = CafeJudge::Isolate

  def iso(log: nil)
    Isolate.new(path: '/usr/local/bin/isolate', box_id: 7, log: log)
  end

  test 'command_for, defaults' do
    assert_equal '/usr/local/bin/isolate  --run -b 7 --meta=meta.json -t 1 -x 1.2 -w 3 -m 1048576   -- /bin/true',
                 iso.command_for('/bin/true')
  end

  test 'command_for, fractional limit' do
    assert_equal '/usr/local/bin/isolate  --run -b 7  -t 0.5 -x 0.7 -w 2.0 -m 1048576   -- /bin/true',
                 iso.command_for('/bin/true', time_limit: 0.5, meta: nil)
  end

  test 'command_for, cgroups and memory' do
    assert_equal '/usr/local/bin/isolate --cg --run -b 7  -t 1 -x 1.2 -w 3 --cg-mem 262144   -- /bin/true',
                 iso.command_for('/bin/true', cg: true, mem_limit: 256, meta: nil)
  end

  test 'command_for, explicit cpu kill and wall limit' do
    assert_equal '/usr/local/bin/isolate  --run -b 7  -t 1 -x 1.2 -w 3.0 -m 1048576   -- /bin/true',
                 iso.command_for('/bin/true', cpu_kill: 1.2, wall_limit: 3.0, meta: nil)
  end

  test 'command_for, one input and one output mount' do
    cmd = iso.command_for('/mybin/a.out 1', input: {'/input': '/w/in'}, output: {'/output': '/w/out'},
                                            isolate_args: ['-p'], meta: '/w/meta.txt')
    assert_equal '/usr/local/bin/isolate  --run -b 7 --meta=/w/meta.txt -t 1 -x 1.2 -w 3 -m 1048576 ' \
                 '-d /output=/w/out:rw -d /input=/w/in -p -- /mybin/a.out 1', cmd
  end

  test 'command_for, run as the current user' do
    assert_includes iso.command_for('/bin/true', uid: true, meta: nil), ' --as-uid=${UID} -- /bin/true'
  end

  test 'kill point and wall limit' do
    assert_equal 1.2, Isolate.kill_point_for(1)
    assert_equal 2.0, Isolate.wall_limit_for(0.5)
    assert_equal 3, Isolate.wall_limit_for(1)
    assert_equal 2.2, Isolate.kill_point_for(1, 1.2)
    assert_equal 0.2, Isolate::EXTRA_TIME
  end

  test 'parse_meta' do
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'meta')
      File.write(file, "time:0.012\ntime-wall:0.050\nmax-rss:3456\nexitcode:3\nstatus:RE\nmessage:Exited with error status 3 \n")
      meta = Isolate.parse_meta(file)
      assert_equal 3, meta['exitcode']
      assert_equal 'RE', meta['status']
      assert_equal 'Exited with error status 3', meta['message']
      assert_equal BigDecimal('0.012'), meta['time']
      assert_kind_of BigDecimal, meta['time']
      assert_equal 3456, meta['max-rss']
    end
    assert_equal({}, Isolate.parse_meta(nil))
  end

  test 'cleanup issues the literal command through the shell' do
    box = iso
    seen = []
    box.define_singleton_method(:system) { |cmd| seen << cmd; true }
    box.cleanup
    box.cleanup(true)
    assert_equal ['/usr/local/bin/isolate --cleanup -b 7 ', '/usr/local/bin/isolate --cleanup -b 7 --cg'], seen
  end

  test 'run, setup and cleanup go through the injected logger and the shell' do
    logged = []
    box = iso(log: ->(m, s = Logger::INFO) { logged << [m, s] })
    captured = []
    Open3.stub(:capture3, ->(cmd) { captured << cmd; ['out', '', nil] }) do
      box.setup(true)
      out, _err, _st, meta = box.run('/bin/true', meta: nil)
      assert_equal 'out', out
      assert_equal({}, meta)
    end
    assert_equal ['/usr/local/bin/isolate --init --cg -b 7',
                  '/usr/local/bin/isolate  --run -b 7  -t 1 -x 1.2 -w 3 -m 1048576   -- /bin/true'], captured
    assert_equal 'ISOLATE setup command: /usr/local/bin/isolate --init --cg -b 7', logged.first.first
    assert_equal Logger::DEBUG, logged.first.last
  end

  # ---- through a real shell, with a stand-in for the isolate binary ----

  # A script in place of isolate: prints its arguments NUL-separated on
  # stdout, then runs `body` (a shell fragment that may use $META, the
  # --meta= value).
  def fake_isolate(dir, body = '')
    file = Pathname.new(dir) + 'fake isolate'
    File.write(file, <<~SH)
      #!/bin/sh
      for a in "$@"; do printf '%s\\0' "$a"; case "$a" in --meta=*) META="${a#--meta=}";; esac; done
      #{body}
    SH
    File.chmod(0o755, file)
    file
  end

  test 'every host path in the command line is one argument whatever its name holds' do
    Dir.mktmpdir do |dir|
      odd = Pathname.new(dir) + "case #{%w[$ ` " ' ; & | ( ) * ? [ ] < > \\ ~ # ! { } = %].join} e"
      odd.mkpath
      box = Isolate.new(path: fake_isolate(dir), box_id: 7)
      out, _err, status = Open3.capture3(box.command_for('/bin/true', input: { '/in': odd + 'input' }, output: { '/out': odd },
                                                                      meta: odd + 'meta.txt'))
      assert status.success?
      argv = out.split("\0")
      assert_includes argv, "--meta=#{odd}/meta.txt"
      assert_includes argv, "/out=#{odd}:rw"
      assert_includes argv, "/in=#{odd}/input"
      assert_equal ['--', '/bin/true'], argv.last(2)
      assert_equal [odd.basename.to_s, 'fake isolate'].sort, Dir.children(dir).sort, 'nothing else ran'
    end
  end

  test 'quoting leaves ordinary paths as they were' do
    line = iso.command_for('/bin/true', input: { '/in': '/j/p/1/input' }, output: { '/out': '/j/s/add_1/output' }, meta: '/j/s/meta.txt')
    assert_equal '/usr/local/bin/isolate  --run -b 7 --meta=/j/s/meta.txt -t 1 -x 1.2 -w 3 -m 1048576 ' \
                 '-d /out=/j/s/add_1/output:rw -d /in=/j/p/1/input  -- /bin/true', line
  end

  test 'with a bound: out, err, the parsed meta and timed_out false' do
    Dir.mktmpdir do |dir|
      box = Isolate.new(path: fake_isolate(dir, "echo err >&2; printf 'exitcode:3\\nstatus:RE\\n' > \"$META\""), box_id: 7)
      out, err, status, meta, timed_out = box.run('/bin/true', meta: Pathname.new(dir) + 'm.txt', bound: 5)
      assert_includes out, '--run'
      assert_equal ["err\n", 0, { 'exitcode' => 3, 'status' => 'RE' }, false], [err, status.exitstatus, meta, timed_out]
    end
  end

  test 'with a bound: no meta file is {} and no exception' do
    Dir.mktmpdir do |dir|
      _out, _err, _status, meta, timed_out = Isolate.new(path: fake_isolate(dir), box_id: 7)
                                                    .run('/bin/true', meta: Pathname.new(dir) + 'none.txt', bound: 5)
      assert_equal [{}, false], [meta, timed_out]
    end
    _out, err, status, meta, timed_out = Isolate.new(path: '/nonexistent/isolate', box_id: 7).run('/bin/true', meta: 'x.txt', bound: 5)
    assert_equal [{}, false, 127], [meta, timed_out, status.exitstatus]
    assert_match(/not found/, err)
  end

  test 'with a bound: past it isolate is killed, timed_out is true and the meta is {} even if one was written' do
    Dir.mktmpdir do |dir|
      box = Isolate.new(path: fake_isolate(dir, "echo status:OK > \"$META\"; sleep 30"), box_id: 7)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      _out, _err, _status, meta, timed_out = box.run('/bin/true', meta: Pathname.new(dir) + 'm.txt', bound: 1)
      assert_equal [{}, true], [meta, timed_out]
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    end
  end

  test 'with a bound and max_output: only that much of each stream is kept' do
    Dir.mktmpdir do |dir|
      box = Isolate.new(path: fake_isolate(dir, 'head -c 100000 /dev/zero | tr "\\0" o; head -c 100000 /dev/zero | tr "\\0" e >&2'),
                        box_id: 7)
      out, err, _status, _meta, timed_out = box.run('/bin/true', meta: nil, bound: 5, max_output: 1000)
      assert_equal [1000, true, 'e' * 1000, false], [out.bytesize, out.end_with?('o' * 900), err, timed_out]
    end
  end
end
