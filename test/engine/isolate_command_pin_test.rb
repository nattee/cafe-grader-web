require 'test_helper'
require 'tmpdir'

# Pins the exact isolate command lines and in-box paths the engine issues, as
# literal strings, so that moving the mechanics into lib/cafe_judge cannot
# change a byte of them.
class IsolateCommandPinTest < ActiveSupport::TestCase
  class Runner
    include IsolateRunner
    include JudgeBase
    def initialize
      @isolate_cmd = '/usr/local/bin/isolate'
      @box_id = 7
    end

    def judge_log(*) = nil
  end

  def capture(&block)
    cmds = []
    fake = lambda do |cmd|
      cmds << cmd
      ['', '', nil]
    end
    Open3.stub(:capture3, fake) { block.call }
    cmds
  end

  def run_cmd(**opts)
    capture { Runner.new.run_isolate('/bin/true', meta: nil, **opts) }.first
  end

  test 'init command' do
    assert_equal ['/usr/local/bin/isolate --init  -b 7'], capture { Runner.new.setup_isolate(7, false) }
    assert_equal ['/usr/local/bin/isolate --init --cg -b 7'], capture { Runner.new.setup_isolate(7, true) }
  end

  test 'cleanup command' do
    Dir.mktmpdir do |dir|
      log = File.join(dir, 'args')
      fake = File.join(dir, 'isolate')
      File.write(fake, "#!/bin/sh\necho \"$*\" >> #{log}\n")
      File.chmod(0o755, fake)
      r = Runner.new
      r.instance_variable_set(:@isolate_cmd, fake)
      r.cleanup_isolate
      r.cleanup_isolate(true)
      assert_equal ["--cleanup -b 7\n", "--cleanup -b 7 --cg\n"], File.readlines(log)
    end
  end

  test 'run command, defaults' do
    assert_equal '/usr/local/bin/isolate  --run -b 7  -t 1 -x 1.2 -w 3 -m 1048576   -- /bin/true', run_cmd
  end

  test 'run command, fractional limit' do
    assert_equal '/usr/local/bin/isolate  --run -b 7  -t 0.5 -x 0.7 -w 2.0 -m 1048576   -- /bin/true', run_cmd(time_limit: 0.5)
  end

  test 'run command, cgroups and memory' do
    assert_equal '/usr/local/bin/isolate --cg --run -b 7  -t 1 -x 1.2 -w 3 --cg-mem 262144   -- /bin/true',
                 run_cmd(cg: true, mem_limit: 256)
  end

  test 'run command, explicit wall limit and kill extra' do
    assert_equal '/usr/local/bin/isolate  --run -b 7  -t 1 -x 2.2 -w 3.0 -m 1048576   -- /bin/true',
                 run_cmd(extra_time: 1.2, wall_limit: 3.0)
  end

  test 'run command, mounts and extra args' do
    cmd = run_cmd(input: {'/input': '/tmp/a/input', '/data': '/tmp/a/data'}, output: {'/output': '/tmp/a/out'},
                  isolate_args: ['-p', '-E PATH', '-d /etc/alternatives'], time_limit: 2, mem_limit: 512)
    assert_equal '/usr/local/bin/isolate  --run -b 7  -t 2 -x 2.2 -w 5 -m 524288 ' \
                 '-d /output=/tmp/a/out:rw -d /input=/tmp/a/input -d /data=/tmp/a/data ' \
                 '-p -E PATH -d /etc/alternatives -- /bin/true', cmd
  end

  test 'run command, run as the current user' do
    assert_equal '/usr/local/bin/isolate  --run -b 7  -t 1 -x 1.2 -w 3 -m 1048576   --as-uid=${UID} -- /bin/true',
                 run_cmd(uid: true)
  end

  test 'cleanup command with cgroups, command string only' do
    r = Runner.new
    seen = []
    box = CafeJudge::Isolate.new(path: '/usr/local/bin/isolate', box_id: 7)
    box.define_singleton_method(:system) { |cmd| seen << cmd; true }
    r.instance_variable_set(:@isolate, box)
    r.cleanup_isolate(true)
    assert_equal ['/usr/local/bin/isolate --cleanup -b 7 --cg'], seen
  end

  test 'a changed box id is picked up by the next command' do
    r = Runner.new
    first = capture { r.run_isolate('/bin/true', meta: nil) }.first
    r.instance_variable_set(:@box_id, 8)
    second = capture { r.run_isolate('/bin/true', meta: nil) }.first
    assert_includes first, ' -b 7 '
    assert_includes second, ' -b 8 '
  end

  test 'run command, meta file' do
    cmd = capture { Runner.new.run_isolate('/bin/true', meta: '/tmp/x/meta.txt') rescue nil }.first
    assert_equal '/usr/local/bin/isolate  --run -b 7 --meta=/tmp/x/meta.txt -t 1 -x 1.2 -w 3 -m 1048576   -- /bin/true', cmd
  end

  test 'language options of the isolate sandbox' do
    assert_equal '-p -d /venv -E HOME -d /etc/alternatives --env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1',
                 CafeJudge::LanguageProfile.for('python').isolate_options
    assert_equal '-p -d /gocache:tmp --env=GOCACHE=/gocache --open-files=1024', CafeJudge::LanguageProfile.for('go').isolate_options
    assert_equal '-p -d /var/lib/ghc --dir=/tmp:tmp', CafeJudge::LanguageProfile.for('haskell').isolate_options
    assert_equal '', CafeJudge::LanguageProfile.for('c').isolate_options
  end

  test 'in-box paths' do
    sub = submissions(:add1_by_admin)
    r = Runner.new
    r.prepare_submission_directory(sub)
    assert_equal '/mybin', r.instance_variable_get(:@isolate_bin_path).to_s
    assert_equal '/source', r.instance_variable_get(:@isolate_source_path).to_s
    assert_equal '/source_manager', r.instance_variable_get(:@isolate_source_manager_path).to_s
    assert_equal '/input', r.instance_variable_get(:@isolate_input_path).to_s
    assert_equal '/input/input.txt', r.instance_variable_get(:@isolate_input_file).to_s
    assert_equal '/output', r.instance_variable_get(:@isolate_output_path).to_s
    assert_equal '/output/stdout.txt', r.instance_variable_get(:@isolate_stdout_file).to_s
    assert_equal '/data', r.instance_variable_get(:@isolate_data_path).to_s
  end
end
