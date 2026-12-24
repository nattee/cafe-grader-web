require 'test_helper'
require 'tmpdir'

# CafeJudge::Compiler on a fake sandbox: what it asks the box to run, the
# files it writes, its outcome and its errors. The per-language pins through
# the legacy adapter are in test/engine/compile_pin_test.rb.
class CafeJudgeCompilerTest < ActiveSupport::TestCase
  # Records setup/run/cleanup; a run answers through on_run(prog, output)
  # (default: exit code 0); the chmod after the compile answers nothing.
  class FakeIsolate
    Call = Struct.new(:prog, :input, :output, :time_limit, :cpu_kill, :wall_limit, :mem_limit, :isolate_args,
                      :meta, :cg, keyword_init: true)
    attr_reader :runs, :events

    def initialize(&on_run)
      @on_run = on_run || ->(_prog, _output) { ['compiled', '', nil, {'exitcode' => 0}] }
      @runs = []
      @events = []
    end

    def setup(cg = false) = @events << [:setup, cg]
    def cleanup(cg = false) = @events << [:cleanup, cg]

    def run(prog, input: {}, output: {}, time_limit: 1, cpu_kill: nil, wall_limit: nil, mem_limit: 1024,
            isolate_args: [], meta: 'meta.json', cg: false, uid: false)
      @runs << Call.new(prog: prog, input: input, output: output, time_limit: time_limit, cpu_kill: cpu_kill,
                        wall_limit: wall_limit, mem_limit: mem_limit, isolate_args: isolate_args, meta: meta, cg: cg)
      @events << [:run, prog]
      return ['', '', nil, {}] if prog.start_with?('/usr/bin/chmod')

      @on_run.call(prog, output)
    end
  end

  # name => [exec_filename, need_cg, the language's isolate options, compile CPU limit, extension]
  LANGS = {
    'cpp' => ['a.out', false, '', 10, 'cpp'],
    'java' => ['run.sh', true, '-d /etc/alternatives', 10, 'java'],
    'pas' => ['submission', false, '-d /etc/alternatives', 10, 'pas'],
    'go' => ['submission', true, '-d /gocache:tmp --env=GOCACHE=/gocache --open-files=1024', 30, 'go'],
    'php' => ['submission', false, '-d /etc/alternatives', 10, 'php'],
    'ruby' => ['submission', false, '', 10, 'rb'],
    'postgres' => ['submission', false, '--share-net', 10, 'sql']
  }.freeze

  setup do
    @dir = Pathname.new(Dir.mktmpdir('cafe-judge-compiler-'))
    @bin = @dir + 'bin'
    @bin.mkpath
    @workspace = CafeJudge::Workspace.new(source_dir: @dir + 'source', manager_dir: @dir + 'source_manager',
                                          compile_dir: @dir + 'compile', compile_result_dir: @dir + 'compile_result',
                                          init_config_file: @dir + 'initializers/postgresql_config.yml', testcases: {})
    [@workspace.source_dir, @workspace.manager_dir, @workspace.compile_dir, @workspace.compile_result_dir].each(&:mkpath)
  end

  teardown { FileUtils.rm_rf(@dir) }

  # compilers: key => file name; each becomes an existing file under @bin
  def host(compilers: {}, isolate_options: {}, compiler_options: {}, compile_process_limits: nil)
    paths = compilers.to_h do |key, file|
      FileUtils.touch(@bin + file)
      [key, (@bin + file).to_s]
    end
    CafeJudge::HostConfig.from_hash({ compiler: paths, isolate_path: '/usr/local/bin/isolate',
                                      isolate_options: isolate_options, compiler_options: compiler_options,
                                      compile_process_limits: compile_process_limits },
                                    builtin_checker_dir: '/c')
  end

  def envelope(lang, source: "int main() {}\n", pretty_name: 'Lang', compile_process_limit: 64)
    exec, cg, options, limit, ext = LANGS.fetch(lang)
    bytes = source.b
    inline = if bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      { 'inline' => source }
    else
      { 'inline' => Base64.strict_encode64(bytes), 'encoding' => 'base64' }
    end
    CafeJudge::Envelope.new(
      'protocol' => 1, 'job' => { 'kind' => 'grade', 'requires' => ["lang:#{lang}"] },
      'submission' => { 'id' => 42, 'language' => lang, 'source' => inline.merge('filename' => "main.#{ext}") },
      'language' => { 'name' => lang, 'pretty_name' => pretty_name, 'exec_filename' => exec, 'need_cg' => cg, 'process_limit' => 1, 'compile_process_limit' => compile_process_limit,
                      'isolate_options' => options, 'compile_timeout_s' => limit, 'compile_wall_s' => 2 * limit + 1 },
      'dataset' => { 'id' => 5, 'problem_id' => 7, 'problem_name' => 'demo', 'time_limit' => 1.0, 'cpu_kill_s' => 1.2,
                     'wall_limit_s' => 3.0, 'memory_limit' => 256, 'network_access' => false,
                     'evaluation_type' => 'default', 'score_type' => 'sum', 'compilation_type' => 'self_contained',
                     'main_filename' => nil, 'initializer_filename' => nil, 'testcases' => [] })
  end

  def compiler_for(lang, host:, isolate: nil, **envelope_options)
    @isolate = isolate || FakeIsolate.new
    CafeJudge::Compiler.for(lang).new(envelope: envelope(lang, **envelope_options), host: host,
                                      workspace: @workspace, box_id: 7, isolate: @isolate)
  end

  test 'cpp: the compile command and sandbox options' do
    result = compiler_for('cpp', host: host(compilers: { cpp: 'g++' })).compile
    call = @isolate.runs.first
    assert_equal "#{@bin}/g++ -o /mybin/a.out -iquote /source -iquote /source_manager -DEVAL -std=gnu++17 -O2 -pipe -s -static " \
                 '/source/main.cpp', call.prog
    assert_equal %w[--processes=64 -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp], call.isolate_args
    assert_equal [10, 10.2, 21, 1024, false], [call.time_limit, call.cpu_kill, call.wall_limit, call.mem_limit, call.cg]
    assert_equal({ '/mybin': @workspace.compile_dir }, call.output)
    assert_equal({ '/source': @workspace.source_dir, '/source_manager': @workspace.manager_dir }, call.input)
    assert_equal @workspace.compile_result_dir + 'compile_meta', call.meta
    chmod = @isolate.runs.last
    assert_equal ['/usr/bin/chmod -R 0777 /mybin', { '/mybin': @workspace.compile_dir }], [chmod.prog, chmod.output]
    assert_equal [[:setup, false], [:run, call.prog], [:run, chmod.prog], [:cleanup, false]], @isolate.events
    assert result.ok
  end

  test 'java: host mount follows the language options' do
    c = compiler_for('java', source: 'public class A {}', host: host(compilers: { javac: 'javac' },
                                                                      isolate_options: { java: '-d /etc/java-21-openjdk' }))
    c.compile
    assert_equal ['--processes=64', '-E', 'PATH', '--dir=/dev=', '--dir=/dev:dev:norec', '--dir=/dev/shm:tmp', '-d /etc/alternatives', '-d /etc/java-21-openjdk'],
                 @isolate.runs.first.isolate_args
    assert_equal "#{@bin}/javac -encoding utf8 /source/A.java -d /mybin", @isolate.runs.first.prog
    assert @isolate.runs.first.cg
    assert_equal 'public class A {}', File.read(@workspace.source_dir + 'A.java')
    assert_equal "#!/bin/sh\njava -cp /mybin A", File.read(@workspace.compile_dir + 'run.sh')
  end

  test 'pascal: the host compiler option is on the command line' do
    compiler_for('pas', host: host(compilers: { pas: 'fpc' }, compiler_options: { pas: '-Fu/units/*' })).compile
    assert_equal "#{@bin}/fpc -O1 -XS -dCONTEST -Fu/units/* -o/mybin/submission /source/main.pas", @isolate.runs.first.prog
    assert_equal ['--processes=64', '-E', 'PATH', '--dir=/dev=', '--dir=/dev:dev:norec', '--dir=/dev/shm:tmp', '-d /etc/alternatives'], @isolate.runs.first.isolate_args
  end

  test 'the compile box holds as many processes as the job says, or as the host says for that language' do
    c = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }), compile_process_limit: 256)
    c.compile
    assert_equal '--processes=256', @isolate.runs.first.isolate_args.first
    refute_includes @isolate.runs.first.isolate_args, '-p'

    c = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }, compile_process_limits: { cpp: 900, java: 2 }))
    c.compile
    assert_equal '--processes=900', @isolate.runs.first.isolate_args.first

    c = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }, compile_process_limits: { 'java' => 2 }))
    c.compile
    assert_equal '--processes=64', @isolate.runs.first.isolate_args.first, 'another language\'s number is not used'
  end

  test 'a compile process limit that is not a positive whole number stops the compile before the sandbox' do
    [0, -1, '64', 2.5].each do |bad|
      c = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }, compile_process_limits: { cpp: bad }))
      e = assert_raises(CafeJudge::Error) { c.compile }
      assert_match(/compile process limit of cpp/, e.message)
      assert_empty @isolate.runs, bad.inspect
    end
  end

  # --- a compile ended by a limit of the box (CompileFault) ---

  def failing(meta, err: '', out: '')
    FakeIsolate.new { |_prog, _output| [out, err, nil, meta] }
  end

  test 'an ordinary compile error has no fault and its message is the compiler output alone' do
    r = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }),
                            isolate: failing({ 'exitcode' => 1, 'status' => 'RE' }, err: "main.cpp:1: error: expected ';'")).compile
    assert_equal [false, nil, "main.cpp:1: error: expected ';'"], [r.ok, r.fault, r.message]
    assert_equal 1, @isolate.runs.count { |c| !c.prog.start_with?('/usr/bin/chmod') }
  end

  test 'CPU time used up: a compile error that says so, with the limit of the language' do
    r = compiler_for('go', host: host(compilers: { go: 'go' }), pretty_name: 'Go',
                           isolate: failing({ 'status' => 'TO', 'message' => 'Time limit exceeded' }, err: 'Time limit exceeded')).compile
    assert_equal [false, :cpu_time], [r.ok, r.fault]
    assert_match(/\AThe compiler was stopped: it worked for more than 30 seconds of CPU time, the limit for compiling a Go submission\./, r.message)
    assert_match(/too heavy to compile/, r.message)
    assert r.message.end_with?("\n\nTime limit exceeded"), 'what the box said follows the sentence'
    assert_equal 1, @isolate.runs.count { |c| !c.prog.start_with?('/usr/bin/chmod') }, 'not tried again'
  end

  test 'memory used up: a compile error that says so (the compiler words, or the cgroup)' do
    r = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }),
                            isolate: failing({ 'exitcode' => 1, 'status' => 'RE' }, err: 'virtual memory exhausted: Cannot allocate memory')).compile
    assert_equal :memory, r.fault
    assert_match(/\AThe compiler ran out of memory: compiling a submission may use 1024 MB\./, r.message)
    r = compiler_for('java', source: 'public class A {}', host: host(compilers: { javac: 'javac' }),
                             isolate: failing({ 'status' => 'SG', 'exitsig' => 9, 'cg-oom-killed' => 1 }, err: 'Caught fatal signal 9')).compile
    assert_equal :memory, r.fault
  end

  test 'wall clock used up without the CPU time: compiled twice, then a grader error that tells the student to submit again' do
    c = compiler_for('go', host: host(compilers: { go: 'go' }),
                           isolate: failing({ 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => 3.2 },
                                            err: 'Time limit exceeded (wall clock)'))
    e = assert_raises(CafeJudge::Compiler::HostFault) { c.compile }
    assert_equal :wall_clock, e.fault
    assert_match(/ran out of wall-clock time \(61 s\) 2 times/, e.message)
    assert_match(/not a problem with your program: please submit again/, e.message_for_user)
    assert_equal 2, @isolate.runs.count { |call| !call.prog.start_with?('/usr/bin/chmod') }
    assert_equal [[:setup, true], [:cleanup, true]] * 2, @isolate.events.reject { |ev| ev.first == :run }
  end

  test 'wall clock reported, but the CPU time was used up: the program, not the host (a compile error, not tried again)' do
    r = compiler_for('java', source: 'public class A {}', host: host(compilers: { javac: 'javac' }),
                             isolate: failing({ 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => 20.1 },
                                              err: 'Time limit exceeded (wall clock)')).compile
    assert_equal :cpu_time, r.fault
    assert_match(/more than 10 seconds of CPU time/, r.message)
    assert_equal 1, @isolate.runs.count { |c| !c.prog.start_with?('/usr/bin/chmod') }
    # exactly at the limit counts as used up; just under it is the host
    at = { 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)' }
    assert_equal :cpu_time, CafeJudge::CompileFault.of(at.merge('time' => 10.0), '', cpu_limit: 10, cpu_known: true)
    assert_equal :wall_clock, CafeJudge::CompileFault.of(at.merge('time' => 9.9), '', cpu_limit: 10, cpu_known: true)
    assert_equal :wall_clock, CafeJudge::CompileFault.of(at, '', cpu_limit: 10, cpu_known: true), 'no CPU time in the meta file'
  end

  test 'wall clock in a box without cgroups: the CPU time is not known, so compiled twice and then a compile error that says both causes' do
    r = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }),
                            isolate: failing({ 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => 0.005 },
                                             err: 'Time limit exceeded (wall clock)')).compile
    assert_equal [false, :time], [r.ok, r.fault]
    assert_match(/\AThe compiler was stopped: it had not finished after 21 seconds, 2 times\. Most likely the program is too heavy/, r.message)
    assert_match(/If the same program compiled before, the judge was busy: submit again\./, r.message)
    assert_equal 2, @isolate.runs.count { |c| !c.prog.start_with?('/usr/bin/chmod') }
    assert_equal :time, CafeJudge::CompileFault.of({ 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => 20.5 }, '',
                                                   cpu_limit: 10, cpu_known: false), 'whatever the number says'
  end

  test 'wall clock once, then a compile that works: the second result stands' do
    answers = [['', 'Time limit exceeded (wall clock)', nil, { 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)' }],
               ['compiled', '', nil, { 'exitcode' => 0 }]]
    r = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }), isolate: FakeIsolate.new { |_p, _o| answers.shift }).compile
    assert_equal [true, nil, 'compiled'], [r.ok, r.fault, r.message]
  end

  test 'the compiler could not start a process: a grader error that names the number and the setting' do
    { 'cpp' => [{ cpp: 'g++' }, "g++: fatal error: cannot execute 'as': vfork: Resource temporarily unavailable"],
      'go' => [{ go: 'go' }, 'go: error obtaining buildID for go tool compile: fork/exec /usr/lib/go/compile: resource temporarily unavailable'],
      'java' => [{ javac: 'javac' }, 'Error: Could not create the Java Virtual Machine.'],
      'ruby' => [{ ruby: 'ruby' }, 'runtime: failed to create new OS thread (have 14 already; errno=11)'] }.each do |lang, (compilers, said)|
      c = compiler_for(lang, source: 'public class A {}', host: host(compilers: compilers, compile_process_limits: { lang => 7 }),
                             isolate: failing({ 'exitcode' => 1, 'status' => 'RE' }, err: "#{said}\nExited with error status 1"))
      e = assert_raises(CafeJudge::Compiler::HostFault, lang) { c.compile }
      assert_equal :process_limit, e.fault
      assert_match(/under --processes=7 \(worker\.yml `compile_process_limits:`/, e.message)
      assert_includes e.message, said
      assert_match(/a limit of the judge is set too low.*please tell the staff/, e.message_for_user)
      assert_equal 1, @isolate.runs.count { |call| !call.prog.start_with?('/usr/bin/chmod') }, 'not tried again'
    end
  end

  test 'php reports on stdout: the fault is read from both streams' do
    r = compiler_for('php', host: host(compilers: { php: 'php' }),
                            isolate: failing({ 'exitcode' => 255, 'status' => 'RE' }, out: 'PHP Fatal error: Out of memory (allocated 1)')).compile
    assert_equal :memory, r.fault
  end

  test 'go compiles with 30 s' do
    compiler_for('go', host: host(compilers: { go: 'go' })).compile
    call = @isolate.runs.first
    assert_equal "#{@bin}/go build -o /mybin/submission /source/main.go", call.prog
    assert_equal [30, 30.2, 61, true], [call.time_limit, call.cpu_kill, call.wall_limit, call.cg]
  end

  test 'the source file on disk is byte-identical, also for non-UTF-8 bytes' do
    ["int x; // \xFF\xFE not UTF-8\n".b, "// กข\r\nint main() {}\n"].each do |source|
      compiler_for('cpp', source: source, host: host(compilers: { cpp: 'g++' })).compile
      assert_equal source.b, File.binread(@workspace.source_dir + 'main.cpp')
    end
  end

  test 'exit code 0 is ok with stdout as message; non-zero is not ok with stderr' do
    ok = FakeIsolate.new { ['all good', 'a warning', nil, {'exitcode' => 0, 'time-wall' => BigDecimal('1.25')}] }
    result = compiler_for('ruby', host: host(compilers: { ruby: 'ruby' }), isolate: ok, source: "puts 1\n").compile
    assert_equal [true, 'all good', 1250], [result.ok, result.message, result.elapsed_ms]
    assert_equal "#!#{@bin}/ruby\nputs 1\n", File.read(@workspace.compile_dir + 'submission'), 'post_compile ran'
    assert_equal 'all good', File.read(@workspace.compile_result_dir + 'compile_output')
    assert_equal 'a warning', File.read(@workspace.compile_result_dir + 'compile_err')

    FileUtils.rm_rf(@workspace.compile_dir.children)
    failed = FakeIsolate.new { ['', "-e:1: syntax error\n", nil, {'exitcode' => 1, 'status' => 'RE'}] }
    result = compiler_for('ruby', host: host(compilers: { ruby: 'ruby' }), isolate: failed, source: "puts(\n").compile
    assert_equal [false, "-e:1: syntax error\n", nil], [result.ok, result.message, result.elapsed_ms]
    assert_empty @workspace.compile_dir.children, 'no post_compile after a failed compile'
  end

  test 'php: the lint message comes from stdout either way' do
    failed = FakeIsolate.new { ['PHP Parse error', 'Errors parsing', nil, {'exitcode' => 255}] }
    result = compiler_for('php', host: host(compilers: { php: 'php' }), isolate: failed).compile
    assert_equal [false, 'PHP Parse error'], [result.ok, result.message]
  end

  test 'the message is not truncated (the sink does that)' do
    long = FakeIsolate.new { ['w' * 20_000, '', nil, {'exitcode' => 0}] }
    assert_equal 20_000, compiler_for('cpp', host: host(compilers: { cpp: 'g++' }), isolate: long).compile.message.length
  end

  test 'no compiler path: an error that names the worker.yml key, with a message for the student' do
    err = assert_raises(CafeJudge::Error) { compiler_for('php', host: host(compilers: {})).compile }
    assert_equal 'No compiler for php on this judge host: worker.yml has no `compiler: php:` path ' \
                 '(run `bin/rails engine:detect`, then `bin/rails engine:langcheck`)', err.message
    assert_equal 'The grader is not set up for Lang (this is not an error in your code; please tell the staff)',
                 err.message_for_user
    assert_equal :missing_compiler, err.failure_class
    assert err.end_job
    assert err.update_submission
    assert_empty @isolate.runs
    assert_empty @isolate.events, 'the box is not even set up'
  end

  test 'a compiler path that does not exist, and a blank pretty name' do
    conf = CafeJudge::HostConfig.from_hash({ compiler: { php: '/nonexistent/bin/php' } }, builtin_checker_dir: '/c')
    err = assert_raises(CafeJudge::Error) { compiler_for('php', host: conf, pretty_name: ' ').compile }
    assert_match %r{the `compiler: php:` path /nonexistent/bin/php does not exist}, err.message
    assert_match(/not set up for php \(/, err.message_for_user)
    assert_nil CafeJudge::Compiler.configuration_error('text', nil, conf), 'a language with no program is never refused'
  end

  test 'java without a public class raises' do
    c = compiler_for('java', source: "class Hidden {}\n", host: host(compilers: { javac: 'javac' }))
    err = assert_raises(CafeJudge::Error) { c.compile }
    assert_equal 'Cannot find a public class in the file', err.message
    assert_equal 'Cannot find a public class in the file', err.message_for_user
    assert_equal [[:setup, true], [:cleanup, true]], @isolate.events
  end

  test 'the box is cleaned up when the sandbox run raises' do
    exploding = FakeIsolate.new { raise 'isolate exploded' }
    c = compiler_for('cpp', host: host(compilers: { cpp: 'g++' }), isolate: exploding)
    assert_equal 'isolate exploded', assert_raises(RuntimeError) { c.compile }.message
    assert_equal [:cleanup, false], @isolate.events.last
  end

  test 'a post_compile that raises is a PostCompileError naming the submission and the language' do
    c = compiler_for('postgres', source: 'SELECT 1;', host: host(compilers: { ruby: 'ruby' }))
    err = assert_raises(CafeJudge::Compiler::PostCompileError) { c.compile }
    assert_kind_of CafeJudge::Error, err
    assert_equal 'Error during post_compile of Sub #42 (Language = postgres), msg = No such file or directory ' \
                 "@ rb_check_realpath_internal - #{@workspace.init_config_file}  ", err.message
    assert_equal [:cleanup, false], @isolate.events.last, 'post_compile runs after the box is cleaned up'
  end

  test 'unknown language' do
    err = assert_raises(CafeJudge::Error) { CafeJudge::Compiler.for('brainfuck') }
    assert_equal 'Unsupported language (brainfuck)', err.message
  end

  test 'every language of COMPILER_PATH_KEYS has a class' do
    CafeJudge::Compiler::COMPILER_PATH_KEYS.each_key do |lang|
      klass = CafeJudge::Compiler.for(lang)
      assert_operator klass, :<, CafeJudge::Compiler, lang
      assert_not_equal CafeJudge::Compiler::Blank, klass, lang
    end
    assert_equal [CafeJudge::Compiler::Blank] * 2, %w[archive text].map { |lang| CafeJudge::Compiler.for(lang) }
  end

  # ---- file names on the compile command line ----

  # Characters a shell gives a meaning to; none is rejected at envelope build.
  SHELL_CHARACTERS = %w[$ ` " ' ; & | ( ) * ? [ ] < > \\ ~ # ! { } = %].join

  # A stand-in for every compiler: prints the arguments it got, NUL-separated.
  def printing_compilers(keys)
    printer = @bin + 'print args'
    File.write(printer, "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\0' \"$a\"; done\n")
    File.chmod(0o755, printer)
    CafeJudge::HostConfig.from_hash({ compiler: keys.to_h { |key| [key, printer.to_s] }, isolate_path: '/usr/local/bin/isolate' },
                                    builtin_checker_dir: '/c')
  end

  # The command line through a real shell; [argv, stderr]
  def through_shell(line)
    out, err, status = Open3.capture3('/bin/sh', '-c', line, chdir: @dir.to_s)
    assert status.success?, err
    [out.split("\0"), err]
  end

  def odd_envelope(lang, exec, ext, with_managers: false)
    name = "n #{SHELL_CHARACTERS} x.#{ext}"
    CafeJudge::Envelope.new(
      'protocol' => 1, 'job' => { 'kind' => 'grade', 'requires' => [] },
      'submission' => { 'id' => 42, 'language' => lang, 'source' => { 'inline' => '', 'filename' => name } },
      'language' => { 'name' => lang, 'pretty_name' => lang, 'exec_filename' => exec, 'need_cg' => false, 'process_limit' => 1, 'compile_process_limit' => 64,
                      'isolate_options' => '', 'compile_timeout_s' => 10, 'compile_wall_s' => 21 },
      'dataset' => { 'id' => 5, 'problem_id' => 7, 'problem_name' => 'demo', 'time_limit' => 1.0, 'cpu_kill_s' => 1.2,
                     'wall_limit_s' => 3.0, 'memory_limit' => 256, 'network_access' => false,
                     'evaluation_type' => 'default', 'score_type' => 'sum',
                     'compilation_type' => with_managers ? 'with_managers' : 'self_contained',
                     'main_filename' => with_managers ? "m #{SHELL_CHARACTERS}.#{ext}" : nil, 'initializer_filename' => nil,
                     'testcases' => [] })
  end

  ODD = { 'cpp' => [:cpp, 'a.out', 'cpp'], 'c' => [:c, 'submission', 'c'], 'go' => [:go, 'submission', 'go'],
          'haskell' => [:haskell, 'submission', 'hs'], 'pas' => [:pas, 'submission', 'pas'], 'php' => [:php, 'submission', 'php'],
          'rust' => [:rust, 'submission', 'rs'], 'ruby' => [:ruby, 'submission', 'rb'] }.freeze

  test 'every file name on a compile command line reaches the compiler as one argument, and nothing else runs' do
    ODD.each do |lang, (key, exec, ext)|
      envelope = odd_envelope(lang, exec, ext)
      c = CafeJudge::Compiler.for(lang).new(envelope: envelope, host: printing_compilers([key]), workspace: @workspace, box_id: 7,
                                            isolate: FakeIsolate.new)
      source = "/source/#{envelope.submission.source_filename}"
      argv, err = through_shell(c.build_compile_command(CafeJudge::BoxPaths::SOURCE + envelope.submission.source_filename,
                                                        CafeJudge::BoxPaths::BIN + exec))
      assert_includes argv, source, lang
      assert_equal '', err, lang
    end
    assert_equal %w[bin compile compile_result source source_manager], Dir.children(@dir).sort, 'nothing else was created'
  end

  test 'cpp with managers: the main file and every manager file are one argument each' do
    envelope = odd_envelope('cpp', 'a.out', 'cpp', with_managers: true)
    File.write(@workspace.manager_dir + "k #{SHELL_CHARACTERS}.cpp", '')
    c = CafeJudge::Compiler.for('cpp').new(envelope: envelope, host: printing_compilers([:cpp]), workspace: @workspace, box_id: 7,
                                           isolate: FakeIsolate.new)
    argv, = through_shell(c.build_compile_command(CafeJudge::BoxPaths::SOURCE_MANAGER + envelope.dataset.main_filename,
                                                  CafeJudge::BoxPaths::BIN + 'a.out'))
    assert_equal ["/source_manager/#{envelope.dataset.main_filename}", "/source_manager/k #{SHELL_CHARACTERS}.cpp"], argv.last(2)
  end

  test 'python: the file names are Python strings inside one shell word' do
    envelope = odd_envelope('python', 'cafe_code.py', 'py')
    c = CafeJudge::Compiler.for('python').new(envelope: envelope, host: printing_compilers([:python]), workspace: @workspace,
                                              box_id: 7, isolate: FakeIsolate.new)
    source = CafeJudge::BoxPaths::SOURCE + envelope.submission.source_filename
    argv, = through_shell(c.build_compile_command(source, CafeJudge::BoxPaths::BIN + 'cafe_code.py'))
    assert_equal '-c', argv[0]
    assert_equal 2, argv.size
    python = %w[/usr/bin/python3 /bin/python3].find { |p| File.executable?(p) }
    skip 'no python3 to read the Python string literals back' unless python
    literals, = Open3.capture2(python, '-c', "import ast, sys\nc = ast.parse(sys.argv[1]).body[1].value\n" \
                                             "print('\\0'.join(a.value for a in c.args), end='')", argv[1])
    assert_equal [source.to_s, '/mybin/cafe_code.pyc'], literals.split("\0")
  end

  # ---- writing into the compile directory ----

  test 'write_compiled replaces a link, a fifo or a directory at its path and never writes through a link' do
    c = compiler_for('ruby', host: host(compilers: { ruby: 'ruby' }))
    scratch = @dir + 'scratch.txt'
    File.write(scratch, "scratch\n")
    target = @workspace.compile_dir + 'submission'
    [-> { File.symlink(scratch, target) }, -> { File.mkfifo(target) }, -> { (target + 'inner').mkpath }].each_with_index do |plant, i|
      plant.call
      c.write_compiled(target, "script #{i}\n")
      assert_equal ["script #{i}\n", true], [File.read(target), File.lstat(target).file?], i
      FileUtils.rm_f(target)
    end
    assert_equal "scratch\n", File.read(scratch)
  end

  test 'copy_into_compile_dir writes a new file of the same name and mode' do
    c = compiler_for('ruby', host: host(compilers: { ruby: 'ruby' }))
    src = @workspace.manager_dir + 'helper.py'
    File.write(src, "x = 1\n")
    File.chmod(0o640, src)
    File.symlink(@dir + 'elsewhere', @workspace.compile_dir + 'helper.py')
    c.copy_into_compile_dir(src)
    copy = @workspace.compile_dir + 'helper.py'
    assert_equal ["x = 1\n", true, 0o640], [File.read(copy), File.lstat(copy).file?, File.stat(copy).mode & 0o777]
    assert_not File.exist?(@dir + 'elsewhere')
  end

  # Inside Rails Encoding.default_internal is UTF-8: a file opened without
  # binmode refuses a binary string with a byte above 127.
  test 'write_compiled and copy_into_compile_dir put bytes out unchanged: Thai text, and bytes that are not UTF-8' do
    c = compiler_for('ruby', host: host(compilers: { ruby: 'ruby' }))
    ["# \u0E01\u0E32\u0E23\nx = 1\n".b, "\xE0\xC3\xFF\x00".b].each_with_index do |bytes, i|
      target = @workspace.compile_dir + "out#{i}"
      c.write_compiled(target, bytes)
      assert_equal bytes, File.binread(target), i
      src = @workspace.manager_dir + "helper#{i}.py"
      File.binwrite(src, bytes)
      c.copy_into_compile_dir(src)
      assert_equal bytes, File.binread(@workspace.compile_dir + "helper#{i}.py"), i
    end
  end

  test 'after the box only regular files and directories stay in the compile directory, at any depth' do
    scratch = @dir + 'scratch.txt'
    File.write(scratch, "scratch\n")
    leave = lambda do |_prog, output|
      mybin = Pathname.new(output.values.first.to_s)
      File.write(mybin + 'a.out', 'BINARY')
      (mybin + 'sub').mkpath
      File.symlink(scratch, mybin + 'sub/linked')
      File.mkfifo(mybin + 'fifo')
      ['compiled', '', nil, { 'exitcode' => 0 }]
    end
    compiler_for('cpp', host: host(compilers: { cpp: 'g++' }), isolate: FakeIsolate.new(&leave)).compile
    assert_equal %w[a.out sub], Dir.glob('**/*', base: @workspace.compile_dir.to_s).sort
    assert_equal "scratch\n", File.read(scratch)
  end
end
