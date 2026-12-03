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
end
