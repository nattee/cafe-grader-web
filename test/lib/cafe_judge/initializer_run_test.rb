require 'test_helper'
require 'tmpdir'
require_relative '../../support/initializer_box_on_host'

# CafeJudge::InitializerRun: a dataset's initializer in the initializer box
# (InitializerBoxOnHost runs the real script on the host with the /cj/...
# paths mapped back), on the host under `checker_sandbox: false`, the
# PostgreSQL pre-check, and the errors that stop the job. The adapter side
# (JudgeBase#run_initializer) is in test/engine/run_initializer_test.rb.
class CafeJudgeInitializerRunTest < ActiveSupport::TestCase
  # What the network pre-check is asked, and its answers: box is what
  # connect_from_box finds, grader what host_can_connect? says.
  class FakeNetwork
    attr_reader :calls, :host_calls

    def initialize(box = :connected, grader: true)
      @box = box
      @grader = grader
      @calls = []
      @host_calls = []
    end

    def connect_from_box(**kw)
      @calls << kw
      @box
    end

    def host_can_connect?(**kw)
      @host_calls << kw
      @grader
    end
  end

  setup do
    @dir = Pathname.new(Dir.mktmpdir('cafe-judge-initializer-'))
    @problem = @dir + 'isolate_problem/5'
    @ds = @problem + 'dsid_9'
    @init_dir = @ds + 'initializers'
    @work = @ds + 'init_workspace'
    [@init_dir, @work].each(&:mkpath)
    @paths = [71, 72].to_h do |id|
      (@problem + id.to_s + 'input').mkpath
      File.write(@problem + id.to_s + 'input/input.txt', "in #{id}\n")
      File.write(@problem + id.to_s + 'answer.txt', "ans #{id}\n")
      [id, CafeJudge::TestcasePaths.new(input_dir: @problem + id.to_s + 'input', input_file: @problem + id.to_s + 'input/input.txt',
                                        answer_file: @problem + id.to_s + 'answer.txt')]
    end
    @network = FakeNetwork.new
    @lines = []
  end

  teardown { FileUtils.rm_rf(@dir) }

  def envelope(evaluation_type: 'default', initializer: 'init.rb')
    CafeJudge::Envelope.new(
      'protocol' => 1, 'job' => { 'kind' => 'grade', 'requires' => [] },
      'submission' => { 'id' => 42, 'language' => 'postgres', 'source' => { 'inline' => '', 'filename' => 'a.sql' } },
      'language' => { 'name' => 'postgres', 'pretty_name' => 'PostgreSQL', 'exec_filename' => 'a.rb', 'need_cg' => false, 'process_limit' => 1, 'compile_process_limit' => 64,
                      'isolate_options' => '--share-net', 'compile_timeout_s' => 10, 'compile_wall_s' => 21 },
      'dataset' => { 'id' => 9, 'problem_id' => 5, 'problem_name' => 'p', 'time_limit' => 1, 'cpu_kill_s' => 1.2,
                     'wall_limit_s' => 3, 'memory_limit' => 64, 'network_access' => false, 'evaluation_type' => evaluation_type,
                     'score_type' => 'sum', 'compilation_type' => 'self_contained', 'main_filename' => nil,
                     'initializer_filename' => initializer,
                     'testcases' => [{ 'id' => 71, 'num' => 1 }, { 'id' => 72, 'num' => 2 }] })
  end

  # script: the initializer's text (written 0755 as init_dir/name);
  # config: whether the PostgreSQL config file is beside it
  def initializer(script: "#!/bin/sh\necho ran\n", name: 'init.rb', config: true, evaluation_type: 'default', host: {},
                  box_meta: nil)
    file = @init_dir + name
    File.write(file, script)
    File.chmod(0o755, file)
    File.write(@init_dir + 'postgresql_config.yml', "database_name: db\n") if config
    @isolate = InitializerBoxOnHost.new(meta: box_meta)
    workspace = CafeJudge::Workspace.new(problem_dir: @problem, init_dir: @init_dir, init_file: file,
                                         init_config_file: @init_dir + 'postgresql_config.yml', init_work_dir: @work,
                                         testcases: @paths)
    CafeJudge::InitializerRun.new(envelope: envelope(evaluation_type: evaluation_type), workspace: workspace, box_id: 98,
                                  host: CafeJudge::HostConfig.from_hash({ isolate_path: '/usr/local/bin/isolate' }.merge(host),
                                                                        builtin_checker_dir: '/builtin'),
                                  isolate: @isolate, network: @network, log: ->(msg, severity = Logger::INFO) { @lines << [severity, msg] })
  end

  def run_record = @isolate.runs.first

  test 'in the box: the argv with in-box paths, read-only mounts, nothing of the host writable' do
    initializer.run
    argv = run_record.prog.shellsplit
    assert_equal ['/cj/init/init.rb', '/cj/init/postgresql_config.yml', '/cj/work'], argv.values_at(0, 2, 3)
    assert_equal({ '/cj/problem': @problem, '/cj/init': @init_dir, '/etc': CafeJudge::InitializerRun::ETC_DIR }, run_record.input,
                 'read-only: the testcase files, the initializer and its config, the box /etc')
    assert_equal({}, run_record.output, 'no directory of the host is writable from the box')
    assert_equal ['-s', '--processes=64', '-E', 'PATH', '-E', 'LANG', '-E', 'LC_ALL', '-E', 'LC_CTYPE',
                  '--env=OPENBLAS_NUM_THREADS=1', '--env=OMP_NUM_THREADS=1', '-d', '/etc/alternatives:maybe',
                  '--dir=/dev=', '--dir=/dev:dev:norec', '--dir=/dev/shm:tmp', '--env=RUBYOPT=-rpathname', '--dir=/cj/work:tmp',
                  '--share-net', '-f 50000'],
                 run_record.isolate_args
    assert_equal [120, 120, 120, 2048, false, 130, 262_144],
                 run_record.to_h.values_at(:time_limit, :cpu_kill, :wall_limit, :mem_limit, :cg, :bound, :max_output)
    assert_equal @ds + 'init_meta.txt', run_record.meta, 'the meta is in the dataset directory, which the box cannot write'
    assert_equal [[:setup, false], [:run, run_record.prog], [:cleanup, false]], @isolate.calls
    assert_empty @work.children, 'the host work directory is not used'
  end

  test 'the JSON argument names every testcase by its in-box paths, in the envelope order' do
    initializer.run
    json = JSON.parse(run_record.prog.shellsplit[1])
    assert_equal({ 'testcases' => {
                   '71' => { 'inp_file' => '/cj/problem/71/input/input.txt', 'ans_file' => '/cj/problem/71/answer.txt' },
                   '72' => { 'inp_file' => '/cj/problem/72/input/input.txt', 'ans_file' => '/cj/problem/72/answer.txt' }
                 } }, json)
    assert_equal %w[71 72], json['testcases'].keys
  end

  test 'the initializer reads the files it is given and writes in its own work directory; its output is kept' do
    script = <<~SH
      #!/bin/sh
      ruby -rjson -e 'JSON.parse(ARGV[0])["testcases"].each { |id, f| File.write(File.join(ARGV[1], id), File.read(f["inp_file"]) + File.read(f["ans_file"])) }' "$1" "$3"
      cat "$3"/71 "$3"/72
      head -c 9 "$2"
      echo note >&2
    SH
    run = initializer(script: script)
    assert_nil run.run
    assert_equal ["in 71\nans 71\nin 72\nans 72\ndatabase_", "note\n"], run.output
    assert_empty @work.children, 'what it wrote went with the box'
  end

  test 'a file name with a space is one argument' do
    initializer(name: 'init (1).rb').run
    assert_equal '/cj/init/init (1).rb', run_record.prog.shellsplit.first
  end

  test 'the exit status is not judged, as before' do
    run = initializer(script: "#!/bin/sh\necho failed >&2\nexit 3\n")
    assert_nil run.run
    assert_equal ['', "failed\n"], run.output
  end

  test 'TO in the box is the timeout of today' do
    error = assert_raises(CafeJudge::Error) do
      initializer(box_meta: { 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)' }).run
    end
    assert_equal 'dataset initializer timed out after 120 s', error.message
    assert_equal [error.message, :initializer_failed, true, true],
                 [error.message_for_user, error.failure_class, error.end_job, error.update_submission]
    assert_equal %i[setup run cleanup], @isolate.calls.map(&:first)
  end

  test 'an initializer past the configured limit is the same timeout, with the limits taken from initializer_timeout' do
    error = assert_raises(CafeJudge::Error) do
      initializer(script: "#!/bin/sh\nsleep 30\n", host: { limits: { initializer_timeout: 1 } }).run
    end
    assert_equal 'dataset initializer timed out after 1 s', error.message
    assert_equal [1, 1, 1, 11], run_record.to_h.values_at(:time_limit, :cpu_kill, :wall_limit, :bound)
  end

  test 'isolate killed at the outer bound is the same timeout' do
    run = initializer
    @isolate.define_singleton_method(:run) { |*, **| ['', '', nil, {}, true] }
    assert_equal 'dataset initializer timed out after 120 s', assert_raises(CafeJudge::Error) { run.run }.message
  end

  test 'XX, or no meta at all, stops the job: the sandbox could not run the initializer' do
    error = assert_raises(CafeJudge::Error) { initializer(box_meta: { 'status' => 'XX', 'message' => 'Cannot mount /x' }).run }
    assert_equal 'dataset initializer could not run in the sandbox: Cannot mount /x', error.message
    assert_equal ["The grader could not prepare this problem's dataset. Please tell the staff.", :initializer_failed],
                 [error.message_for_user, error.failure_class]

    run = initializer
    @isolate.define_singleton_method(:run) { |*, **| ['', "sh: 1: /no/isolate: not found\n", nil, {}, false] }
    assert_equal 'dataset initializer could not run in the sandbox: sh: 1: /no/isolate: not found',
                 assert_raises(CafeJudge::Error) { run.run }.message
  end

  test 'a stale meta file is gone before the run' do
    run = initializer
    File.write(@ds + 'init_meta.txt', "status:XX\n")
    seen = nil
    box_run = @isolate.method(:run)
    @isolate.define_singleton_method(:run) do |prog, **kw|
      seen = File.exist?(kw[:meta])
      box_run.call(prog, **kw)
    end
    run.run
    assert_equal false, seen
  end

  test "the host's options for the initializer box come before the write cap; the memory is checker_memory_mb" do
    initializer(host: { isolate_options: { initializer: '-d /opt/ruby', checker: '-d /elsewhere' },
                        limits: { checker_memory_mb: 512 } }).run
    assert_equal ['--share-net', '-d /opt/ruby', '-f 50000'], run_record.isolate_args.last(3)
    assert_equal 512, run_record.mem_limit
  end

  test 'the box /etc is mounted before /etc/alternatives, which isolate binds onto it' do
    initializer.run
    line = CafeJudge::Isolate.new(path: '/usr/local/bin/isolate', box_id: 98)
                             .command_for(run_record.prog, input: run_record.input, isolate_args: run_record.isolate_args)
    etc = line.index("-d /etc=#{Shellwords.escape(CafeJudge::InitializerRun::ETC_DIR.to_s)}")
    assert etc, line
    assert_operator etc, :<, line.index('-d /etc/alternatives:maybe')
  end

  test 'the box /etc names localhost and nothing else, and has the mount point for /etc/alternatives' do
    etc = CafeJudge::InitializerRun::ETC_DIR
    assert_equal "127.0.0.1\tlocalhost\n", File.read(etc + 'hosts')
    assert_equal "hosts: files\n", File.read(etc + 'nsswitch.conf')
    assert (etc + 'alternatives').directory?
    assert_equal %w[alternatives hosts nsswitch.conf], etc.children.map { |c| c.basename.to_s }.sort
  end

  # ---- an initializer the box cannot start; exit statuses ----

  test 'exit 127 or 126 at the top (the box could not start it) stops the job, naming the likely cause' do
    { 127 => "/usr/bin/env: 'ruby': No such file or directory", 126 => 'execve("/cj/init/init.rb"): Permission denied' }.each do |code, said|
      run = initializer
      @isolate.define_singleton_method(:run) do |*, **|
        ['', "#{said}\n", nil, { 'status' => 'RE', 'exitcode' => code, 'message' => "Exited with error status #{code}" }, false]
      end
      error = assert_raises(CafeJudge::InitializerRun::NotStarted) { run.run }
      assert_equal "dataset initializer could not run in the sandbox: exit #{code} (#{said}) — the program or the interpreter " \
                   'its first line names is probably not visible in the box; run bin/rails engine:langcheck (row initializer:ruby) ' \
                   'and bin/rails engine:detect', error.message
      assert_equal ["The grader could not prepare this problem's dataset. Please tell the staff.", :initializer_failed, true, true],
                   [error.message_for_user, error.failure_class, error.end_job, error.update_submission]
      assert_kind_of CafeJudge::Error, error
    end
  end

  test 'a shebang naming an interpreter that is not there: exit 127 through the box, the same error' do
    run = initializer(script: "#!/usr/bin/env cafe-judge-no-such-interpreter\n")
    error = assert_raises(CafeJudge::InitializerRun::NotStarted) { run.run }
    assert_match(/\Adataset initializer could not run in the sandbox: exit 127 \(.*cafe-judge-no-such-interpreter.*\) — /, error.message)
  end

  test 'any other exit status, or a signal, is not judged and is logged as a warning with it' do
    run = initializer(script: "#!/bin/sh\necho failed >&2\nexit 3\n")
    assert_nil run.run
    severity, line = @lines.find { |_, msg| msg.include?('init finished') }
    assert_equal Logger::WARN, severity
    assert_match(/init finished: RE exit 3 Exited with error status 3 \(exit status not judged\)\n-- stdout --\n-- stderr --\nfailed\n/, line)

    @lines.clear
    assert_nil initializer(script: "#!/bin/sh\nkill -TERM $$\n").run
    severity, line = @lines.find { |_, msg| msg.include?('init finished') }
    assert_equal Logger::WARN, severity
    assert_match(/init finished: SG signal 15 .*\(exit status not judged\)/, line)

    @lines.clear
    initializer.run
    assert_equal [Logger::INFO, 'exit 0'], [@lines.find { |_, msg| msg.include?('init finished') }.first,
                                           @lines.map(&:last).join[/init finished: (exit 0)/, 1]]
  end

  test 'on the host a non-zero exit is a warning too, and 127 stays unjudged there, as before' do
    run = initializer(script: "#!/bin/sh\nexit 127\n", host: { checker_sandbox: false })
    assert_nil run.run
    severity, line = @lines.find { |_, msg| msg.include?('init finished') }
    assert_equal Logger::WARN, severity
    assert_match(/init finished: pid \d+ exit 127 \(exit status not judged\)/, line)
  end

  test 'a workspace without the config file (or another path) is a library error naming it, before any box' do
    run = initializer
    run.workspace.init_config_file = nil
    error = assert_raises(CafeJudge::Error) { run.command(in_box: true) }
    assert_equal 'dataset initializer of dataset #9 cannot run: the workspace gives no init_config_file', error.message
    assert_equal :initializer_failed, error.failure_class
    assert_raises(CafeJudge::Error) { run.run }
    assert_empty @isolate.calls
    run.workspace.init_work_dir = nil
    assert_match(/gives no init_config_file, init_work_dir\z/, assert_raises(CafeJudge::Error) { run.command(in_box: false) }.message)
  end

  test 'a file outside the mounted directory is a library error, not an ArgumentError' do
    run = initializer
    run.workspace.init_file = @dir + 'elsewhere/init.rb'
    error = assert_raises(CafeJudge::Error) { run.command(in_box: true) }
    assert_match(/cannot run: .*elsewhere\/init\.rb is not inside .*initializers, which the initializer box mounts\z/, error.message)
  end

  # ---- the command line, literally ----

  def command_line(run)
    record = run_record
    CafeJudge::Isolate.new(path: '/usr/local/bin/isolate', box_id: 98)
                      .command_for(record.prog, input: record.input, output: record.output, isolate_args: record.isolate_args,
                                   meta: record.meta, time_limit: record.time_limit, cpu_kill: record.cpu_kill,
                                   wall_limit: record.wall_limit, mem_limit: record.mem_limit, cg: record.cg)
       .gsub(@dir.to_s, 'DIR').gsub(Shellwords.escape(CafeJudge::InitializerRun::ETC_DIR.to_s), 'ETC')
  end

  OPTIONS = '-s --processes=64 -E PATH -E LANG -E LC_ALL -E LC_CTYPE --env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1 ' \
            '-d /etc/alternatives:maybe --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp --env=RUBYOPT=-rpathname --dir=/cj/work:tmp'
  JSON_ARG = '\\{\\"testcases\\":\\{\\"71\\":\\{\\"inp_file\\":\\"/cj/problem/71/input/input.txt\\",\\"ans_file\\":\\"/cj/problem/71/answer.txt\\"\\},' \
             '\\"72\\":\\{\\"inp_file\\":\\"/cj/problem/72/input/input.txt\\",\\"ans_file\\":\\"/cj/problem/72/answer.txt\\"\\}\\}\\}'

  test 'the initializer box command line of a PostgreSQL dataset' do
    run = initializer
    run.run
    assert_equal '/usr/local/bin/isolate  --run -b 98 --meta=DIR/isolate_problem/5/dsid_9/init_meta.txt -t 120 -x 120 -w 120 ' \
                 '-m 2097152 -d /cj/problem=DIR/isolate_problem/5 -d /cj/init=DIR/isolate_problem/5/dsid_9/initializers ' \
                 "-d /etc=ETC #{OPTIONS} --share-net -f 50000 -- /cj/init/init.rb #{JSON_ARG} " \
                 '/cj/init/postgresql_config.yml /cj/work', command_line(run)
  end

  test 'the initializer box command line of any other dataset' do
    run = initializer(config: false)
    run.run
    assert_equal '/usr/local/bin/isolate  --run -b 98 --meta=DIR/isolate_problem/5/dsid_9/init_meta.txt -t 120 -x 120 -w 120 ' \
                 '-m 2097152 -d /cj/problem=DIR/isolate_problem/5 -d /cj/init=DIR/isolate_problem/5/dsid_9/initializers ' \
                 "-d /etc=ETC #{OPTIONS} -f 50000 -- /cj/init/init.rb #{JSON_ARG} " \
                 '/cj/init/postgresql_config.yml /cj/work', command_line(run)
  end

  # ---- PostgreSQL datasets: the network and the pre-check ----

  POSTGRES_FOR_USER = 'The grader is not set up for database problems. Please tell the staff.'

  def precheck_error(network)
    @network = network
    run = initializer
    error = assert_raises(CafeJudge::Error) { run.run }
    assert_equal [POSTGRES_FOR_USER, :initializer_failed, true, true],
                 [error.message_for_user, error.failure_class, error.end_job, error.update_submission]
    assert_equal [{ box_id: 98, host: run.host, address: '127.0.0.1', port: 5432 }], @network.calls
    assert_empty @isolate.calls, 'checked before the initializer runs'
    assert_equal Logger::ERROR, @lines.find { |_, msg| msg.include?('PostgreSQL pre-check') }&.first
    error
  end

  test 'a sandbox that cannot connect while the grader can: the gate refuses, the text names the setting' do
    error = precheck_error(FakeNetwork.new(:not_connected, grader: true))
    assert_equal "This judge host's sandbox cannot reach PostgreSQL (127.0.0.1:5432): set `sandbox_network: postgres: true` " \
                 'in worker.yml and reinstall the firewall rule (bin/rails engine:netgate)', error.message
    assert_equal [{ address: '127.0.0.1', port: 5432 }], @network.host_calls
  end

  test 'neither the sandbox nor the grader can connect: nothing listens, the text says so' do
    error = precheck_error(FakeNetwork.new(:not_connected, grader: false))
    assert_equal "Nothing accepts connections at PostgreSQL's address on this judge host (127.0.0.1:5432), from a sandbox or " \
                 'from the grader: start PostgreSQL there, or make it listen on that address', error.message
  end

  test "the check's own sandbox did not run: the text says so, not the gate" do
    error = precheck_error(FakeNetwork.new(:box_error, grader: true))
    assert_equal 'The PostgreSQL check could not run a sandbox on this judge host (isolate failed or timed out, or the box has ' \
                 'no bash): run bin/rails engine:langcheck', error.message
    assert_empty @network.host_calls
  end

  test 'evaluation type postgres is a PostgreSQL dataset even without the config file' do
    @network = FakeNetwork.new(:not_connected)
    run = initializer(config: false, evaluation_type: 'postgres')
    assert run.postgres?
    assert_raises(CafeJudge::Error) { run.run }
  end

  test 'a PostgreSQL dataset whose box reaches PostgreSQL runs, with the host network' do
    initializer(config: true).run
    assert_equal 1, @network.calls.size
    assert_empty @network.host_calls
    assert_includes run_record.isolate_args, '--share-net'
  end

  test 'a config file by another name does not make a PostgreSQL dataset' do
    run = initializer(config: false)
    other = @init_dir + 'settings.yml'
    File.write(other, "a: 1\n")
    run.workspace.init_config_file = other
    assert_not run.postgres?
  end

  test 'any other initializer is not checked and gets no network' do
    @network = FakeNetwork.new(:not_connected)
    run = initializer(config: false)
    assert_not run.postgres?
    run.run
    assert_empty @network.calls
    assert_not_includes run_record.isolate_args, '--share-net'
    assert_includes run_record.isolate_args, '--dir=/cj/work:tmp'
  end

  # ---- checker_sandbox: false ----

  test 'checker_sandbox: false runs the initializer on the host, as before: host paths, no box' do
    script = "#!/bin/sh\nprintf '%s\\n' \"$1\" \"$2\" \"$3\"\ntouch \"$3/was-here\"\n"
    run = initializer(script: script, config: false, host: { checker_sandbox: false })
    run.run
    assert_empty @isolate.calls
    assert_empty @network.calls, 'not a PostgreSQL dataset'
    json, config, work = run.output.first.lines.map(&:chomp)
    assert_equal({ 'inp_file' => (@problem + '71/input/input.txt').to_s, 'ans_file' => (@problem + '71/answer.txt').to_s },
                 JSON.parse(json)['testcases']['71'])
    assert_equal [(@init_dir + 'postgresql_config.yml').to_s, @work.to_s], [config, work]
    assert (@work + 'was-here').exist?, 'the host work directory, as before'
  end

  test 'checker_sandbox: false still runs the PostgreSQL pre-check: the run boxes must reach PostgreSQL' do
    @network = FakeNetwork.new(:not_connected, grader: true)
    run = initializer(script: "#!/bin/sh\ntouch \"$3/was-here\"\n", host: { checker_sandbox: false })
    assert_equal CafeJudge::InitializerRun::POSTGRES_MESSAGE, assert_raises(CafeJudge::Error) { run.run }.message
    assert_equal 1, @network.calls.size
    assert_not (@work + 'was-here').exist?, 'the initializer did not run'

    @network = FakeNetwork.new(:connected)
    run = initializer(script: "#!/bin/sh\ntouch \"$3/was-here\"\n", host: { checker_sandbox: false })
    run.run
    assert_equal 1, @network.calls.size
    assert (@work + 'was-here').exist?, 'then it runs on the host'
  end

  test 'checker_sandbox: false keeps the timeout of today' do
    run = initializer(script: "#!/bin/sh\nsleep 30\n", config: false, host: { checker_sandbox: false, limits: { initializer_timeout: 1 } })
    error = assert_raises(CafeJudge::Error) { run.run }
    assert_equal ['dataset initializer timed out after 1 s', :initializer_failed], [error.message, error.failure_class]
  end
end
