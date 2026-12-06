require 'test_helper'
require 'tmpdir'
require_relative '../support/checker_box_on_host'

# Pins what evaluating one testcase does today, as literal values: the box
# calls (set-up, the run command line per language with its limits, mounts,
# isolate options and redirects, the chmod run, clean-up), the files written,
# how isolate's meta becomes a verdict for every status, the checker command
# line and how its output becomes a result and a score for every evaluation
# type, the Evaluation columns written, and every error raised. Driven
# through the app's entry point
# (Evaluator.get_evaluator(sub).new(...).execute(sub, testcase)), whose
# signature the move of run-and-check into lib/cafe_judge keeps, so this file
# passed unchanged before and after it. Since the uploaded checkers moved
# into the sandbox (Task 9 of the judge-pool phase 0) their command line is
# the checker box's isolate line; every result is as before, and the old
# on-host line is pinned under `checker_sandbox: false`.
#
# Fakes: the sandbox (CafeJudge::Isolate), the dataset download
# (prepare_worker_dataset), the binary download (prepare_executable), and,
# for the network gate's self-test, isolate's own commands under
# CafeJudge::BoundedRun.call. The checkers are real programs: diff, the two
# scripts of lib/checker, and shell scripts standing in for uploaded
# checkers, which the fake box runs on the host with its mounts mapped back
# (CheckerBoxOnHost). Command lines are compared byte for byte.
class EvaluatePinTest < ActiveSupport::TestCase
  ISOLATE = '/usr/local/bin/isolate'.freeze
  BOX = 99

  # Records every box call; `run` records the exact command line the real
  # CafeJudge::Isolate would execute and answers through on_run.
  class FakeIsolate
    attr_reader :path, :box_id, :calls, :attached, :bounds

    def initialize(real, on_run)
      @real = real
      @on_run = on_run
      @calls = []
      @attached = []
      @bounds = []
    end

    def attach(path, box_id)
      @attached << [path, box_id]
      @path = path
      @box_id = box_id
      self
    end

    def setup(cg = false)
      @calls << [:setup, cg]
      ['', '', nil]
    end

    def cleanup(cg = false)
      @calls << [:cleanup, cg]
      true
    end

    # bound, max_output: only the checker box has them (the outer BoundedRun
    # of CafeJudge::Isolate#run); they are not part of the command line
    def run(prog, bound: nil, max_output: nil, **kw)
      @calls << [:run, @real.command_for(prog, **kw)]
      @bounds << bound
      return ['', '', nil, {}] if prog.start_with?('/usr/bin/chmod')
      return CheckerBoxOnHost.execute(prog, max_output: max_output, **kw) if prog.start_with?('/cj/')

      @on_run.call(prog, kw)
    end
  end

  # isolate's own commands for the network self-test (exit status only)
  FakeStatus = Struct.new(:exitstatus) do
    def success? = exitstatus.zero?
  end

  CLEAN = { 'time' => BigDecimal('0.010'), 'time-wall' => BigDecimal('0.012'), 'max-rss' => BigDecimal('1234'),
            'exitcode' => 0 }.freeze

  BEFORE = { 'result' => 'partial', 'time' => 777, 'memory' => 888, 'score' => '0.5', 'result_text' => 'old',
             'isolate_message' => 'old msg', 'output' => 'kept' }.freeze

  setup do
    @dir = Dir.mktmpdir('evaluate-pin-')
    @conf = Rails.configuration.worker
    @saved = @conf.to_h.slice(:compiler, :isolate_path, :isolate_options, :compiler_options, :limits, :sandbox_network,
                              :checker_sandbox).transform_values(&:dup)
    @saved_judge_path = @conf[:directory][:judge_path]
    @conf[:directory][:judge_path] = "#{@dir}/judge"
    @conf[:compiler] = { digital: "#{@dir}/bin/Digital.jar" }
    @conf[:isolate_path] = ISOLATE
    @conf[:isolate_options] = { java: '-d /etc/java-21-openjdk' }
    %i[compiler_options limits sandbox_network checker_sandbox].each { |key| @conf.delete(key) }

    @sub = submissions(:add1_by_admin)
    @tc = testcases(:tc_add_1)
    @dataset = @tc.dataset
    Evaluation.where(submission: @sub).delete_all
    Evaluation.create!(submission: @sub, testcase: @tc, result: :partial, time: 777, memory: 888, score: 0.5,
                       result_text: 'old', isolate_message: 'old msg', output: 'kept')
    @prepared = []
    reset_gate
  end

  teardown do
    %i[compiler isolate_path isolate_options compiler_options limits sandbox_network checker_sandbox].each do |key|
      @saved.key?(key) ? @conf[key] = @saved[key] : @conf.delete(key)
    end
    @conf[:directory][:judge_path] = @saved_judge_path
    FileUtils.rm_rf(@dir)
    reset_gate
  end

  # the network gate's module, wherever it lives (its 60-second proof is per process)
  def reset_gate
    (defined?(CafeJudge::SandboxNetwork) ? CafeJudge::SandboxNetwork : SandboxNetwork).reset!
  end

  def use(lang)
    language = Language.find_by(name: lang) || Language.create!(name: lang, pretty_name: lang.capitalize, ext: lang)
    @sub.update_columns(language_id: language.id)
    @sub.reload
  end

  def sub_dir = "#{@dir}/judge/isolate_submission/#{@sub.id}"
  def prob_dir = "#{@dir}/judge/isolate_problem/#{@dataset.problem.id}"
  def ds_dir = "#{prob_dir}/dsid_#{@dataset.id}"

  def norm(text)
    text.to_s.gsub(sub_dir, 'SUB').gsub(ds_dir, 'DS').gsub(prob_dir, 'PROB').gsub("#{@dir}/bin", 'BIN')
        .gsub(Rails.root.to_s, 'ROOT')
  end

  # A program run that writes stdout (unless nil) where isolate's /output is
  # mounted and ends the way meta says.
  def run_ok(stdout: "3\n", err: "OK (0.010 sec real, 0.012 sec wall)\n", meta: CLEAN)
    lambda do |_prog, kw|
      File.write(Pathname.new(kw[:output][:'/output'].to_s) + 'stdout.txt', stdout) if stdout
      ['', err, nil, meta]
    end
  end

  def stopped(meta) = run_ok(stdout: nil, err: "#{meta['message']}\n", meta: meta)

  def evaluate!(on_run: run_ok, checker: nil, answers: true, chain_id: nil, on_prepare: nil)
    @fake = FakeIsolate.new(CafeJudge::Isolate.new(path: ISOLATE, box_id: BOX), on_run)
    fake = @fake
    prepared = @prepared
    ev = Evaluator.get_evaluator(@sub).new('test-worker', BOX)
    ev.define_singleton_method(:prepare_worker_dataset) do |ds, type|
      prepared << type
      on_prepare&.call
      prepare_dataset_directory(ds)
      ds.testcases.each do |t|
        prepare_testcase_directory(nil, t)
        File.write(@input_file, t.input)
        File.write(@ans_file, t.sol) if answers
      end
      if checker && @prob_checker_file
        File.write(@prob_checker_file, checker)
        File.chmod(0o755, @prob_checker_file)
      end
    end
    ev.define_singleton_method(:prepare_executable) do
      @mybin_path = @bin_path + @box_id.to_s
      @mybin_path.mkpath
    end
    CafeJudge::Isolate.stub(:new, ->(path:, box_id:, log: nil) { fake.attach(path, box_id) }) do
      ev.execute(@sub, @tc, chain_id: chain_id)
    end
  end

  def calls = @fake.calls.map { |name, arg| name == :run ? norm(arg) : [name, arg] }

  def row
    e = Evaluation.find_by!(submission: @sub, testcase: @tc)
    e.attributes.slice(*BEFORE.keys).merge('score' => e.score&.to_s)
  end

  def success = EngineResponse::Result.success(result_description: 'Evaluation completed successfully')

  # every checker command run, as [normalized argv, timeout]; the commands still run
  def with_checker_runs
    real = CafeJudge::BoundedRun.method(:call)
    runs = []
    recorder = lambda do |cmd, timeout:|
      runs << [cmd.map { |arg| norm(arg) }, timeout]
      real.call(cmd, timeout: timeout)
    end
    CafeJudge::BoundedRun.stub(:call, recorder) { yield runs }
  end

  def out_file = 'SUB/add_1/output/stdout.txt'
  def ans_file = "PROB/#{@tc.id}/answer.txt"
  def in_file = "PROB/#{@tc.id}/input/input.txt"

  def chmod_line(cg: false)
    "#{ISOLATE} #{'--cg' if cg} --run -b 99  -t 1 -x 1.2 -w 3 #{cg ? '--cg-mem' : '-m'} 1048576 " \
      '-d /output=SUB/add_1/output:rw  -- /usr/bin/chmod 0666 /output/stdout.txt'
  end

  # ---- the run command, per language ----

  test 'cpp: the run command line, the box calls, the files, the result' do
    use('cpp')
    with_checker_runs do |runs|
      assert_equal success, evaluate!
      assert_equal [[['diff', '-q', '-b', '-B', '-Z', out_file, ans_file], 30]], runs
    end
    assert_equal [[:setup, false],
                  "#{ISOLATE}  --run -b 99 --meta=SUB/add_1/meta.txt -t 1.0 -x 1.2 -w 3.0 -m 262144 " \
                  "-d /output=SUB/add_1/output:rw -d /input=PROB/#{@tc.id}/input -d /data=DS/data -d /mybin=SUB/bin/99 " \
                  "-E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp --processes=1  -o /output/stdout.txt --stderr-to-stdout -i /input/input.txt -f 50000 -- /mybin/a.out #{@tc.id}",
                  "#{ISOLATE}  --run -b 99  -t 1 -x 1.2 -w 3 -m 1048576 -d /output=SUB/add_1/output:rw  -- " \
                  '/usr/bin/chmod 0666 /output/stdout.txt',
                  [:cleanup, false]], calls
    assert_equal [[ISOLATE, BOX]], @fake.attached.uniq
    assert_equal [:all], @prepared
    assert_equal BEFORE.merge('result' => 'correct', 'time' => 10, 'memory' => 1234, 'score' => '1.0', 'result_text' => ''), row
    assert_equal "OK (0.010 sec real, 0.012 sec wall)\n", File.read("#{sub_dir}/add_1/stderr.txt")
    assert_equal "3\n", File.read("#{sub_dir}/add_1/output/stdout.txt")
    assert_equal %w[add_1 add_1/output add_1/output/stdout.txt add_1/stderr.txt bin bin/99 compile compile_result lib source source_manager],
                 Dir.glob('**/*', base: sub_dir).sort
    assert_equal 0o777, File.stat("#{sub_dir}/add_1/output").mode & 0o777
  end

  # language => [cgroups, processes the run box may hold, isolate options of the run (built-in, then the host's),
  #              stdin from input.txt, program]
  RUN = {
    'c' => [false, 1, '', true, 'submission'],
    'cpp' => [false, 1, '', true, 'a.out'],
    'python' => [true, 64, '-d /venv -E HOME -d /etc/alternatives --env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1', true,
                 'cafe_code.py'],
    'ruby' => [false, 1, '', true, 'submission'],
    'java' => [true, 256, '-d /etc/alternatives -d /etc/java-21-openjdk', true, 'run.sh'],
    'digital' => [true, 256, '-d /etc --dir=/tmp:tmp -d /my_lib=BIN', false, 'run.sh'],
    'haskell' => [false, 64, '-d /var/lib/ghc --dir=/tmp:tmp', true, 'submission'],
    'php' => [false, 1, '-d /etc/alternatives', true, 'submission'],
    'pas' => [false, 1, '-d /etc/alternatives', true, 'submission'],
    'rust' => [false, 64, '-d /etc/alternatives', true, 'submission'],
    'go' => [true, 256, '-d /gocache:tmp --env=GOCACHE=/gocache --open-files=1024', true, 'submission'],
    'postgres' => [false, 64, '--share-net', true, 'submission'],
    'archive' => [false, 1, '', true, 'submission'],
    'text' => [false, 1, '', true, 'submission']
  }.freeze

  test 'every language: cgroups, isolate options, stdin redirect and program of the run' do
    RUN.each do |lang, (cg, processes, options, redirect, program)|
      use(lang)
      FileUtils.rm_rf(sub_dir)
      assert_equal success, evaluate!, lang
      run = "#{ISOLATE} #{'--cg' if cg} --run -b 99 --meta=SUB/add_1/meta.txt -t 1.0 -x 1.2 -w 3.0 " \
            "#{cg ? '--cg-mem' : '-m'} 262144 " \
            "-d /output=SUB/add_1/output:rw -d /input=PROB/#{@tc.id}/input -d /data=DS/data -d /mybin=SUB/bin/99 " \
            "-E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp --processes=#{processes} #{options} -o /output/stdout.txt#{' --stderr-to-stdout -i /input/input.txt' if redirect} " \
            "-f 50000 -- /mybin/#{program} #{@tc.id}"
      assert_equal [[:setup, cg], run, chmod_line(cg: cg), [:cleanup, cg]], calls, lang
    end
  end

  test 'the limits of the dataset as isolate gets them (the column is a decimal)' do
    use('c')
    { 0.1 => '-t 0.1 -x 0.3 -w 1.2', 1.1 => '-t 1.1 -x 1.3 -w 3.2', 0.37 => '-t 0.37 -x 0.57 -w 1.74',
      2 => '-t 2.0 -x 2.2 -w 5.0', 0.5 => '-t 0.5 -x 0.7 -w 2.0', 10.25 => '-t 10.25 -x 10.45 -w 21.5' }.each do |limit, line|
      @dataset.update_columns(time_limit: limit, memory_limit: 512)
      @tc.reload
      evaluate!
      assert_includes calls[1], " --meta=SUB/add_1/meta.txt #{line} -m 524288 -d ", limit
    end
  end

  # ---- isolate's meta, branch by branch ----

  def stop_with(meta)
    with_checker_runs do |runs|
      assert_equal success, evaluate!(on_run: stopped(meta))
      assert_empty runs, 'no checker runs after isolate stopped the program'
    end
    row
  end

  test 'SG is a crash with the time, the memory and the message' do
    meta = { 'status' => 'SG', 'message' => 'Caught fatal signal 11', 'time' => BigDecimal('0.05'),
             'time-wall' => BigDecimal('0.06'), 'max-rss' => BigDecimal('2000'), 'exitsig' => BigDecimal('11') }
    assert_equal BEFORE.merge('result' => 'crash', 'time' => 50, 'memory' => 2000, 'isolate_message' => 'Caught fatal signal 11'),
                 stop_with(meta)
  end

  test 'SG past the time limit is still a crash: the status decides, not the time' do
    meta = { 'status' => 'SG', 'message' => 'Caught fatal signal 6', 'time' => BigDecimal('1.5'), 'max-rss' => BigDecimal('9') }
    assert_equal BEFORE.merge('result' => 'crash', 'time' => 1500, 'memory' => 9, 'isolate_message' => 'Caught fatal signal 6'),
                 stop_with(meta)
  end

  test 'SG of the memory limit (cgroup OOM kill) is a crash' do
    meta = { 'status' => 'SG', 'message' => 'Caught fatal signal 9', 'time' => BigDecimal('0.2'), 'max-rss' => BigDecimal('262144'),
             'cg-oom-killed' => BigDecimal('1') }
    assert_equal BEFORE.merge('result' => 'crash', 'time' => 200, 'memory' => 262_144, 'isolate_message' => 'Caught fatal signal 9'),
                 stop_with(meta)
  end

  test 'a stopped run without CPU time takes the wall time, and without either 0' do
    meta = { 'status' => 'SG', 'message' => 'm', 'time-wall' => BigDecimal('0.4'), 'max-rss' => BigDecimal('5') }
    assert_equal BEFORE.merge('result' => 'crash', 'time' => 400, 'memory' => 5, 'isolate_message' => 'm'), stop_with(meta)
    assert_equal BEFORE.merge('result' => 'crash', 'time' => 0, 'memory' => nil, 'isolate_message' => 'n'),
                 stop_with({ 'status' => 'SG', 'message' => 'n' })
  end

  test 'RE is a crash' do
    meta = { 'status' => 'RE', 'message' => 'Exited with error status 1', 'exitcode' => 1, 'time' => BigDecimal('0.03'),
             'time-wall' => BigDecimal('0.04'), 'max-rss' => BigDecimal('300') }
    assert_equal BEFORE.merge('result' => 'crash', 'time' => 30, 'memory' => 300, 'isolate_message' => 'Exited with error status 1'),
                 stop_with(meta)
  end

  test 'TO of the CPU limit stores the CPU time and clears the result text' do
    meta = { 'status' => 'TO', 'message' => 'Time limit exceeded', 'time' => BigDecimal('1.107'), 'time-wall' => BigDecimal('2.6'),
             'max-rss' => BigDecimal('100'), 'exitsig' => BigDecimal('9') }
    assert_equal BEFORE.merge('result' => 'time_limit', 'time' => 1107, 'memory' => 100, 'isolate_message' => 'Time limit exceeded',
                              'result_text' => nil), stop_with(meta)
  end

  test 'TO of the wall clock stores the wall time and the note' do
    meta = { 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => BigDecimal('0.003'),
             'time-wall' => BigDecimal('3.1'), 'max-rss' => BigDecimal('100') }
    assert_equal BEFORE.merge('result' => 'time_limit', 'time' => 3100, 'memory' => 100,
                              'isolate_message' => 'Time limit exceeded (wall clock)',
                              'result_text' => 'wall clock limit reached: the program was waiting, not computing'), stop_with(meta)
    meta.delete('time-wall')
    assert_equal 3, stop_with(meta)['time'], 'no wall time in the meta: the CPU time'
  end

  test 'XX writes only the message and grader_error, and the job completes' do
    assert_equal BEFORE.merge('result' => 'grader_error', 'isolate_message' => 'box broke'),
                 stop_with({ 'status' => 'XX', 'message' => 'box broke' })
  end

  test 'any other status is an unknown error' do
    meta = { 'status' => 'ZZ', 'message' => 'odd', 'time' => BigDecimal('0.2'), 'max-rss' => BigDecimal('7') }
    assert_equal BEFORE.merge('result' => 'unknown_error', 'time' => 200, 'memory' => 7, 'isolate_message' => 'odd'), stop_with(meta)
  end

  test 'a clean exit past the time limit is judged by the checker: only isolate says TO' do
    evaluate!(on_run: run_ok(meta: CLEAN.merge('time' => BigDecimal('1.1'))))
    assert_equal BEFORE.merge('result' => 'correct', 'time' => 1100, 'memory' => 1234, 'score' => '1.0', 'result_text' => ''), row
  end

  # ---- the checker, per evaluation type ----

  def evaluation_type(type) = @dataset.update_columns(evaluation_type: Dataset.evaluation_types.fetch(type))

  # @runs: the checker commands run on the host; box_checks: the argv of
  # each checker run in the box
  def judged(stdout, checker: nil)
    with_checker_runs do |runs|
      assert_equal success, evaluate!(on_run: run_ok(stdout: stdout), checker: checker)
      @runs = runs
    end
    row.slice('result', 'score', 'result_text')
  end

  def box_checks = calls.grep(String).grep(/ -- \/cj\//).map { |line| line.split(' -- ', 2).last.shellsplit }

  def in_box(*argv) = [['/cj/checker/checker (1)', *argv]]
  def box_in = '/cj/tc/input/input.txt'
  def box_out = '/cj/out/stdout.txt'
  def box_ans = '/cj/tc/answer.txt'

  test 'default: diff ignoring whitespace amounts and blank lines' do
    assert_equal({ 'result' => 'correct', 'score' => '1.0', 'result_text' => '' }, judged("3  \n\n"))
    assert_equal [[['diff', '-q', '-b', '-B', '-Z', out_file, ans_file], 30]], @runs
    assert_equal({ 'result' => 'wrong', 'score' => '0.0', 'result_text' => '' }, judged("4\n"))
  end

  test 'exact: plain diff' do
    evaluation_type(:exact)
    assert_equal({ 'result' => 'correct', 'score' => '1.0', 'result_text' => '' }, judged("3\n"))
    assert_equal [[['diff', '-q', out_file, ans_file], 30]], @runs
    assert_equal({ 'result' => 'wrong', 'score' => '0.0', 'result_text' => '' }, judged("3  \n"))
  end

  test 'relative: the script of lib/checker' do
    evaluation_type(:relative)
    assert_equal({ 'result' => 'correct', 'score' => '1.0', 'result_text' => '' }, judged("3.0000001\n"))
    assert_equal [[['ROOT/lib/checker/relative.rb', in_file, out_file, ans_file], 30]], @runs
    assert_equal({ 'result' => 'wrong', 'score' => '0.0', 'result_text' => '' }, judged("3.01\n"))
  end

  test 'postgres: the script of lib/checker, CMS-style score and comment' do
    evaluation_type(:postgres)
    assert_equal({ 'result' => 'correct', 'score' => '1.0', 'result_text' => '' }, judged("3\n"))
    assert_equal [[['ROOT/lib/checker/postgres_checker.rb', in_file, out_file, ans_file], 30]], @runs
    assert_equal({ 'result' => 'partial', 'score' => '0.8', 'result_text' => 'Column names are not correct' }, judged("4\n"))
  end

  def custom(type)
    evaluation_type(type)
    @dataset.checker.attach(io: StringIO.new(''), filename: 'checker (1)')
  end

  def script(body) = "#!/bin/sh\n#{body}\n"

  test 'custom_testlib: argv input, output, answer; score on stdout, comment on stderr' do
    custom(:custom_testlib)
    assert_equal({ 'result' => 'partial', 'score' => '0.5', 'result_text' => 'half' },
                 judged("3\n", checker: script('echo 0.5; echo half >&2')))
    assert_equal in_box(box_in, box_out, box_ans), box_checks
    assert_empty @runs, 'nothing runs on the host'
    assert_equal({ 'result' => 'correct', 'score' => '1.0', 'result_text' => '' },
                 judged("3\n", checker: script('echo 1; echo translate:success >&2')))
    assert_equal({ 'result' => 'wrong', 'score' => '0.0', 'result_text' => '' },
                 judged("3\n", checker: script('echo 0; echo translate:wrong >&2')))
    assert_equal({ 'result' => 'partial', 'score' => '1.0', 'result_text' => '' }, judged("3\n", checker: script('echo 1.5')),
                 'clamped to 0..1')
    assert_equal({ 'result' => 'partial', 'score' => '0.0', 'result_text' => '' }, judged("3\n", checker: script('echo -0.5')))
  end

  test 'custom_testlib_raw: a raw score, clamped only to what the column holds' do
    custom(:custom_testlib_raw)
    assert_equal({ 'result' => 'partial', 'score' => '-3.5', 'result_text' => 'raw' },
                 judged("3\n", checker: script('echo -3.5; echo raw >&2')))
    assert_equal in_box(box_in, box_out, box_ans), box_checks
    assert_equal({ 'result' => 'partial', 'score' => '1000000000.0', 'result_text' => '' },
                 judged("3\n", checker: script('echo 1000000000000')))
    assert_equal({ 'result' => 'partial', 'score' => '1.0', 'result_text' => '' }, judged("3\n", checker: script('echo 1')))
  end

  test 'cms_comparator: argv input, answer, output' do
    custom(:cms_comparator)
    assert_equal({ 'result' => 'wrong', 'score' => '0.0', 'result_text' => 'no' }, judged("3\n", checker: script('echo 0; echo no >&2')))
    assert_equal in_box(box_in, box_ans, box_out), box_checks
  end

  test 'custom_cafe: argv language, testcase number, files, 10; two lines of output' do
    custom(:custom_cafe)
    assert_equal({ 'result' => 'correct', 'score' => '1.0', 'result_text' => '' }, judged("3\n", checker: script('echo CORRECT; echo 10')))
    assert_equal in_box('c', '1', box_in, box_out, box_ans, '10'), box_checks
    assert_equal({ 'result' => 'wrong', 'score' => '0.0', 'result_text' => '' }, judged("3\n", checker: script('echo incorrect; echo 0')))
    assert_equal({ 'result' => 'partial', 'score' => '0.7', 'result_text' => 'nice one' },
                 judged("3\n", checker: script('echo "COMMENT:nice one"; echo 7')))
    assert_equal({ 'result' => 'grader_error', 'score' => nil, 'result_text' => '(cafe-checker) output from checker is malformed' },
                 judged("3\n", checker: script('echo CORRECT')))
    assert_equal({ 'result' => 'grader_error', 'score' => nil, 'result_text' => '(cafe-checker) output from checker is malformed' },
                 judged("3\n", checker: script('echo maybe; echo 5')))
  end

  test 'checker output that is not valid UTF-8 gives the normal verdict, the comment cleaned' do
    custom(:custom_testlib)
    assert_equal({ 'result' => 'partial', 'score' => '0.5', 'result_text' => "ok\uFFFD" },
                 judged("3\n", checker: script("echo 0.5; printf 'ok\\377' >&2")))
    @conf[:checker_sandbox] = false
    assert_equal({ 'result' => 'partial', 'score' => '0.5', 'result_text' => "ok\uFFFD" },
                 judged("3\n", checker: script("echo 0.5; printf 'ok\\377' >&2")), 'on the host too')
  end

  test 'a custom checker that fails is a grader error on this testcase, with its stderr and status' do
    custom(:custom_testlib)
    got = judged("3\n", checker: script('echo bad >&2; exit 1'))
    assert_equal ['grader_error', nil], got.values_at('result', 'score')
    assert_equal "ERROR IN CHECKER!!!\n-- stderr --\nbad\n-- status -- exit 1", got['result_text']
  end

  test 'a custom checker that hangs is cut off at the configured bound' do
    @conf[:limits] = { checker_timeout: 1 }
    custom(:custom_testlib)
    assert_equal({ 'result' => 'grader_error', 'score' => nil, 'result_text' => '(cafe-checker) checker timed out after 1 s' },
                 judged("3\n", checker: script('sleep 30')))
    assert_includes calls[5], ' -t 1 -x 1 -w 1 -m 2097152 '
    assert_equal [nil, nil, 11], @fake.bounds, 'isolate itself is killed 10 s past the bound'
  end

  # The box sequence of an uploaded checker, and its isolate line byte for
  # byte: the run's box cleaned, the same box set up again without cgroups,
  # the testcase directory, the output and the checker read-only and
  # nothing of the host writable, its streams through isolate's (-s), 64
  # processes, 30 s CPU and wall clock, 2 GB, its own /dev/shm, no network.
  test 'an uploaded checker: the box calls and the checker box command line' do
    custom(:custom_testlib)
    judged("3\n", checker: script('echo 1'))
    assert_equal [[:setup, false], :run, :chmod, [:cleanup, false], [:setup, false],
                  "#{ISOLATE}  --run -b 99 --meta=SUB/add_1/check_meta.txt -t 30 -x 30 -w 30 -m 2097152 " \
                  "-d /cj/tc=PROB/#{@tc.id} -d /cj/out=SUB/add_1/output -d /cj/checker=DS/checker " \
                  '-s --processes=64 -E PATH -E LANG -E LC_ALL -E LC_CTYPE --env=OPENBLAS_NUM_THREADS=1 --env=OMP_NUM_THREADS=1 ' \
                  '-d /etc/alternatives:maybe --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp -f 50000 -- ' \
                  '/cj/checker/checker\\ \\(1\\) /cj/tc/input/input.txt /cj/out/stdout.txt /cj/tc/answer.txt',
                  [:cleanup, false]],
                 calls.each_with_index.map { |c, i| [1, 2].include?(i) ? %i[run chmod][i - 1] : c }
    assert_equal [nil, nil, 40], @fake.bounds
    assert_equal [[:setup, false], [:cleanup, false]], @fake.calls.values_at(0, 3)
    assert_not File.exist?("#{sub_dir}/add_1/check"), 'no result directory: nothing the box writes reaches the host'
  end

  test "a host's isolate_options: checker: joins the checker box only" do
    @conf[:isolate_options] = { checker: '-d /opt/ruby' }
    custom(:custom_testlib)
    judged("3\n", checker: script('echo 1'))
    assert_includes calls[5], ' --dir=/dev/shm:tmp -d /opt/ruby -f 50000 -- '
    assert_not_includes calls[1], '/opt/ruby'
  end

  test 'checker_sandbox: false runs the uploaded checker on the host, as before' do
    @conf[:checker_sandbox] = false
    custom(:custom_testlib)
    assert_equal({ 'result' => 'partial', 'score' => '0.5', 'result_text' => 'half' },
                 judged("3\n", checker: script('echo 0.5; echo half >&2')))
    assert_equal [[['DS/checker/checker (1)', in_file, out_file, ans_file], 30]], @runs
    assert_equal [:setup, :run, :run, :cleanup], @fake.calls.map(&:first), 'no checker box'
    got = judged("3\n", checker: script('echo bad >&2; exit 1'))
    assert_match(/\AERROR IN CHECKER!!!\n-- stderr --\nbad\n-- status -- pid \d+ exit 1\z/, got['result_text'])
  end

  test 'the checker comment is cut to 250 characters' do
    custom(:custom_testlib)
    assert_equal "#{'c' * 247}...", judged("3\n", checker: script("echo 0.5; printf '#{'c' * 300}' >&2"))['result_text']
    assert_equal 'c' * 250, judged("3\n", checker: script("echo 0.5; printf '#{'c' * 250}' >&2"))['result_text']
  end

  # ---- errors ----

  test 'a custom evaluation type without its checker file is a grader error, nothing written' do
    custom(:custom_testlib)
    error = assert_raises(GraderError) { evaluate! }
    assert_equal ['Checker file does not exists', 'Checker file does not exists', @sub.id, true, true],
                 [error.message, error.message_for_user, error.submission_id, error.end_job, error.update_submission]
    assert_equal BEFORE, row
    assert_equal [:setup, :run, :run, :cleanup], @fake.calls.map(&:first), 'raised after the run, from the checker'
  end

  test 'a custom evaluation type with no checker attached is the same grader error' do
    evaluation_type(:custom_cafe)
    error = assert_raises(GraderError) { evaluate! }
    assert_equal ['Checker file does not exists', @sub.id], [error.message, error.submission_id]
  end

  test 'a missing output file is a plain RuntimeError (the job is retried), nothing written' do
    error = assert_raises(RuntimeError) { evaluate!(on_run: run_ok(stdout: nil)) }
    assert_instance_of RuntimeError, error
    assert_equal "Output file [#{out_file}] does not exists", norm(error.message)
    assert_equal BEFORE, row
  end

  test 'a missing answer file is a plain RuntimeError too' do
    error = assert_raises(RuntimeError) { evaluate!(answers: false) }
    assert_instance_of RuntimeError, error
    assert_equal "Answer file [#{ans_file}] does not exists", norm(error.message)
  end

  test 'a run that raises still cleans the box up, and writes nothing' do
    boom = ->(_prog, _kw) { raise Errno::EIO, 'isolate' }
    assert_raises(Errno::EIO) { evaluate!(on_run: boom) }
    assert_equal [[:setup, false], :run, [:cleanup, false]], calls.map { |c| c.is_a?(String) ? :run : c }
    assert_equal BEFORE, row
    assert_not File.exist?("#{sub_dir}/add_1/stderr.txt")
  end

  # ---- an output that is not a regular file ----

  # The program's run leaves something other than a regular file where its
  # output goes: a wrong answer (`-`, score 0), no checker of any kind runs,
  # and the job completes (no grader error, no retry).
  def not_regular(type = nil, &plant)
    custom(type) if type
    lambda do |_prog, kw|
      plant.call(Pathname.new(kw[:output][:'/output'].to_s) + 'stdout.txt')
      ['', "OK\n", nil, CLEAN]
    end
  end

  def assert_not_regular_is_wrong(on_run, checker: nil)
    with_checker_runs do |runs|
      assert_equal success, evaluate!(on_run: on_run, checker: checker)
      assert_empty runs, 'no checker runs on the host'
    end
    assert_empty calls.grep(String).grep(%r{ -- /cj/}), 'no checker box'
    assert_equal({ 'result' => 'wrong', 'score' => '0.0', 'result_text' => 'output is not a regular file' },
                 row.slice('result', 'score', 'result_text'))
  end

  def scratch_file
    path = File.join(@dir, 'scratch.txt')
    File.write(path, "3\n")
    path
  end

  test 'output that is not a regular file is a wrong answer, for a built-in and an uploaded checker' do
    assert_not_regular_is_wrong(not_regular { |out| File.symlink(scratch_file, out) })
    assert_not_regular_is_wrong(not_regular(:custom_testlib) { |out| File.symlink(scratch_file, out) }, checker: script('echo 1'))
  end

  test 'output that is not a regular file, of other kinds: also a wrong answer' do
    assert_not_regular_is_wrong(not_regular { |out| File.mkfifo(out) })
    assert_not_regular_is_wrong(not_regular { |out| Dir.mkdir(out) })
  end

  test 'with checker_sandbox: false the same' do
    @conf[:checker_sandbox] = false
    assert_not_regular_is_wrong(not_regular(:custom_cafe) { |out| File.mkfifo(out) }, checker: script('echo CORRECT; echo 10'))
  end

  test 'a stale stdout.txt is gone before the program runs' do
    FileUtils.mkdir_p("#{sub_dir}/add_1/output")
    File.write("#{sub_dir}/add_1/output/stdout.txt", "stale\n")
    seen = nil
    plain = run_ok
    evaluate!(on_run: lambda { |prog, kw|
      seen = File.exist?("#{sub_dir}/add_1/output/stdout.txt")
      plain.call(prog, kw)
    })
    assert_equal false, seen
    assert_equal 'correct', row['result']
  end

  test 'with no evaluation row yet, the row is created' do
    Evaluation.where(submission: @sub).delete_all
    assert_equal success, evaluate!
    assert_equal BEFORE.merge('result' => 'correct', 'time' => 10, 'memory' => 1234, 'score' => '1.0', 'result_text' => '',
                              'isolate_message' => nil, 'output' => nil), row
    assert_equal 1, Evaluation.where(submission: @sub).count
  end

  # The job loaded the testcase before it was deleted: the row is still
  # written for it (there is no foreign key), and the job ends as usual.
  test 'a testcase deleted during the job still gets its row, and the job completes' do
    Evaluation.where(submission: @sub).delete_all
    plain = run_ok
    deleted = lambda do |prog, kw|
      Testcase.where(id: @tc.id).delete_all
      plain.call(prog, kw)
    end
    assert_equal success, evaluate!(on_run: deleted)
    assert_equal ['correct', 1], [Evaluation.find_by!(submission: @sub, testcase_id: @tc.id).result,
                                  Evaluation.where(submission: @sub).count]
  end

  test 'a blank code name (Unicode spaces too) makes the directory the testcase number' do
    [nil, '', ' ', "\u3000"].each do |code|
      @tc.update_columns(code_name: code)
      FileUtils.rm_rf(sub_dir)
      assert_equal success, evaluate!, code.inspect
      assert_includes calls[1], ' --meta=SUB/1/meta.txt ', code.inspect
      assert_includes calls[1], ' -d /output=SUB/1/output:rw ', code.inspect
      assert_equal "3\n", File.read("#{sub_dir}/1/output/stdout.txt"), code.inspect
      assert_equal 'correct', row['result']
    end
  end

  # The case directory is named after the code name, and its path reaches
  # isolate's command line. The line is run through a real shell here, with
  # a script in place of isolate that prints the arguments it got.
  test 'a testcase code name is one argument on the command line whatever characters it holds' do
    code = "t #{%w[$ ` " ' ; & | ( ) * ? [ ] < > \\ ~ # ! { } = %].join}"
    @tc.update_columns(code_name: code)
    assert_equal success, evaluate!
    printer = Pathname.new(@dir) + 'print args'
    File.write(printer, "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\0' \"$a\"; done\n")
    File.chmod(0o755, printer)
    run_line = @fake.calls[1].last
    out, _err, status = Open3.capture3(run_line.sub(ISOLATE, Shellwords.escape(printer.to_s)))
    assert status.success?
    argv = out.split("\0")
    assert_includes argv, "--meta=#{sub_dir}/#{code}/meta.txt"
    assert_includes argv, "/output=#{sub_dir}/#{code}/output:rw"
    assert_equal ['--', '/mybin/submission', @tc.id.to_s], argv.last(3)
    assert_equal "3\n", File.read("#{sub_dir}/#{code}/output/stdout.txt")
    assert_equal ['judge', 'print args'], Dir.children(@dir).sort, 'nothing else was created'
  end

  test 'a superseded chain writes no evaluation' do
    old = Job.create!(job_type: :compile, arg: @sub.id, status: :process)
    Job.create!(job_type: :compile, arg: @sub.id, status: :wait)
    assert_equal EngineResponse::Result.failure(error: Job::SUPERSEDED_RESULT), evaluate!(chain_id: old.id)
    assert_equal BEFORE, row
  end

  # ---- empty limits ----

  { time_limit: 'time limit', memory_limit: 'memory limit' }.each do |column, name|
    test "an empty #{name} is a grader error before anything is prepared or run" do
      @dataset.update_columns(column => nil, network_access: true)
      @conf[:sandbox_network] = { allow: ['192.0.2.10:443'] }
      isolate_commands = []
      CafeJudge::BoundedRun.stub(:call, ->(cmd, **) { isolate_commands << cmd }) do
        error = assert_raises(GraderError) { evaluate! }
        assert_equal ["Dataset ##{@dataset.id} has no #{name} (#{column} is empty)",
                      "This problem's dataset has no #{name} set; ask the staff to set it.", @sub.id, true, true],
                     [error.message, error.message_for_user, error.submission_id, error.end_job, error.update_submission]
      end
      assert_empty @fake.calls
      assert_empty isolate_commands, 'not even the gate self-test'
      assert_empty @prepared
      assert_not File.exist?(sub_dir)
      assert_equal BEFORE, row
    end
  end

  test 'both limits empty: the time limit is named' do
    @dataset.update_columns(time_limit: nil, memory_limit: nil)
    assert_equal "This problem's dataset has no time limit set; ask the staff to set it.",
                 assert_raises(GraderError) { evaluate! }.message_for_user
  end

  # ---- the network gate ----

  test 'a network dataset on a host with no allow list is a grader error before anything is prepared' do
    @dataset.update_columns(network_access: true)
    error = assert_raises(GraderError) { evaluate! }
    assert_equal 'This judge host does not allow network access for submissions: worker.yml has no usable ' \
                 '`sandbox_network: allow:` list or the firewall rule is not installed (bin/rails engine:netgate)', error.message
    assert_equal 'The grader is not set up for problems that need network access. Please tell the staff.', error.message_for_user
    assert_equal [@sub.id, true, true], [error.submission_id, error.end_job, error.update_submission]
    assert_empty @fake.calls
    assert_empty @prepared
    assert_not File.exist?(sub_dir)
    assert_equal BEFORE, row
  end

  # The self-test's isolate commands answer as on a host with the gate
  # installed; anything else (the checker's diff) really runs.
  def with_proven_gate
    @conf[:sandbox_network] = { allow: ['192.0.2.10:443'] }
    real = CafeJudge::BoundedRun.method(:call)
    seen = []
    fake = lambda do |cmd, timeout:|
      next real.call(cmd, timeout: timeout) unless cmd.first == ISOLATE

      seen << cmd.join(' ').sub(%r{/dev/tcp/127\.0\.0\.1/\d+\z}, '/dev/tcp/127.0.0.1/PORT')
      if cmd[1] == '--run'
        ['', "/bin/bash: connect: Connection refused\nExited with error status 1\n", FakeStatus.new(1), false]
      else
        ['', '', FakeStatus.new(0), false]
      end
    end
    CafeJudge::BoundedRun.stub(:call, fake) { yield }
    seen
  end

  test 'a network dataset behind a proven gate runs with --share-net, once; the self-test runs once' do
    @dataset.update_columns(network_access: true)
    use('cpp')
    probes = with_proven_gate { assert_equal success, evaluate! }
    assert_equal ["#{ISOLATE} --init -b 99",
                  "#{ISOLATE} --run -b 99 --share-net -w 5 -E LC_ALL=C -- /bin/bash -c exec 3<>/dev/tcp/127.0.0.1/PORT",
                  "#{ISOLATE} --cleanup -b 99"], probes
    assert_equal "#{ISOLATE}  --run -b 99 --meta=SUB/add_1/meta.txt -t 1.0 -x 1.2 -w 3.0 -m 262144 " \
                 "-d /output=SUB/add_1/output:rw -d /input=PROB/#{@tc.id}/input -d /data=DS/data -d /mybin=SUB/bin/99 " \
                 "-E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp --processes=1  --share-net -o /output/stdout.txt --stderr-to-stdout -i /input/input.txt -f 50000 -- /mybin/a.out #{@tc.id}",
                 calls[1]
    assert_equal chmod_line, calls[2], 'the chmod run has no network'
    assert_equal 'correct', row['result']
  end

  test 'more than 60 s between the two gate questions: the self-test runs again' do
    @dataset.update_columns(network_access: true)
    use('cpp')
    gate = defined?(CafeJudge::SandboxNetwork) ? CafeJudge::SandboxNetwork : SandboxNetwork
    now = 1000.0
    probes = gate.stub(:monotonic_now, -> { now }) do
      with_proven_gate { assert_equal success, evaluate!(on_prepare: -> { now += 61 }) }
    end
    three = ["#{ISOLATE} --init -b 99",
             "#{ISOLATE} --run -b 99 --share-net -w 5 -E LC_ALL=C -- /bin/bash -c exec 3<>/dev/tcp/127.0.0.1/PORT",
             "#{ISOLATE} --cleanup -b 99"]
    assert_equal three * 2, probes
    assert_equal 1, calls[1].scan('--share-net').size
    assert_equal 'correct', row['result']
  end

  test "a host's isolate_options with --share-net is used as written: once, among the options" do
    @conf[:isolate_options] = { cpp: '--share-net' }
    use('cpp')
    evaluate!
    assert_includes calls[1], ' -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp --processes=1 --share-net -o /output/stdout.txt '
    @dataset.update_columns(network_access: true)
    with_proven_gate { evaluate! }
    assert_includes calls[1], ' -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp --processes=1 --share-net -o /output/stdout.txt '
    assert_equal 1, calls[1].scan('--share-net').size
  end

  test 'postgres already shares the network: a network dataset does not add it twice' do
    @dataset.update_columns(network_access: true)
    use('postgres')
    with_proven_gate { evaluate! }
    assert_includes calls[1], ' -E PATH --dir=/dev= --dir=/dev:dev:norec --dir=/dev/shm:tmp --processes=64 --share-net -o /output/stdout.txt '
    assert_equal 1, calls[1].scan('--share-net').size
  end
end
