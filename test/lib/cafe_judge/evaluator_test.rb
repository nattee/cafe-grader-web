require 'test_helper'
require 'tmpdir'
require_relative '../../support/checker_box_on_host'

# CafeJudge::Evaluator on a fake sandbox that writes the program's output
# and answers with a canned meta: what it asks the box to run, how the meta
# becomes the fields of a TestcaseResult, the network gate. The checker is
# the real CafeJudge::Checker with the real diff; an uploaded checker runs
# through the same fake box (CheckerBoxOnHost). The same through the
# legacy adapter, per language and with the Evaluation columns, is pinned in
# test/engine/evaluate_pin_test.rb.
class CafeJudgeEvaluatorTest < ActiveSupport::TestCase
  class FakeIsolate
    Run = Struct.new(:prog, :input, :output, :time_limit, :cpu_kill, :wall_limit, :mem_limit, :isolate_args, :meta, :cg,
                     keyword_init: true)
    attr_reader :runs, :chmods, :checks, :setups, :cleanups, :seen_output, :events

    def initialize(stdout:, meta:, err:, on_run: nil)
      @stdout = stdout
      @meta = meta
      @err = err
      @on_run = on_run
      @runs = []
      @chmods = []
      @checks = []
      @events = []
      @setups = 0
      @cleanups = 0
    end

    def setup(cg = false)
      @events << [:setup, cg]
      @setups += 1
    end

    def cleanup(cg = false)
      @events << [:cleanup, cg]
      @cleanups += 1
    end

    # an uploaded checker in the box (a program under /cj/) really runs, on the host
    def run(prog, input: {}, output: {}, time_limit: 1, cpu_kill: nil, wall_limit: nil, mem_limit: 1024,
            isolate_args: [], meta: 'meta.json', cg: false, uid: false, bound: nil, max_output: nil)
      call = Run.new(prog: prog, input: input, output: output, time_limit: time_limit, cpu_kill: cpu_kill,
                     wall_limit: wall_limit, mem_limit: mem_limit, isolate_args: isolate_args, meta: meta, cg: cg)
      @events << [:run, prog.split.first]
      if prog.start_with?('/usr/bin/chmod')
        @chmods << call
        return ['', '', nil, {}]
      end
      if prog.start_with?('/cj/')
        @checks << call
        return CheckerBoxOnHost.execute(prog, input: input, output: output, wall_limit: wall_limit, meta: meta,
                                              max_output: max_output)
      end
      @runs << call
      out_file = Pathname.new(output.values.first.to_s) + 'stdout.txt'
      @seen_output = out_file.exist?
      @on_run&.call
      File.write(out_file, @stdout) if @stdout
      ['', @err, nil, @meta]
    end
  end

  CLEAN = { 'time' => BigDecimal('0.010'), 'time-wall' => BigDecimal('0.012'), 'max-rss' => BigDecimal('1234'),
            'exitcode' => 0 }.freeze

  setup do
    @dir = Pathname.new(Dir.mktmpdir('cafe-judge-evaluator-'))
    @tc = CafeJudge::Envelope::TestcaseInfo.new(id: 7, num: 1, code_name: 'add_1', group: 1, weight: 1, input: nil, answer: nil)
    @paths = CafeJudge::TestcasePaths.new(input_dir: @dir + 'tc/input', input_file: @dir + 'tc/input/input.txt',
                                          answer_file: @dir + 'tc/answer.txt', case_dir: @dir + 'sub/add_1',
                                          output_dir: @dir + 'sub/add_1/output', output_file: @dir + 'sub/add_1/output/stdout.txt',
                                          meta_file: @dir + 'sub/add_1/meta.txt', stderr_file: @dir + 'sub/add_1/stderr.txt')
    [@paths.input_dir, @paths.output_dir, @dir + 'data', @dir + 'bin'].each(&:mkpath)
    File.write(@paths.input_file, "1 2\n")
  end

  teardown { FileUtils.rm_rf(@dir) }

  # the network gate: answers `proven`, counts the questions
  def gate(proven:)
    g = Object.new
    g.instance_variable_set(:@asked, 0)
    g.define_singleton_method(:asked) { @asked }
    g.define_singleton_method(:gate_proven?) do |box_id:, host:|
      @asked += 1
      raise 'the box and the host reach the gate' unless box_id == 99 && host.is_a?(CafeJudge::HostConfig)

      proven
    end
    g
  end

  def envelope(language:, isolate_options:, need_cg:, process_limit:, exec_filename:, time_limit:, cpu_kill_s:, wall_limit_s:, memory_limit:,
               network_access:, evaluation_type:)
    CafeJudge::Envelope.new(
      'protocol' => 1, 'job' => { 'kind' => 'grade', 'requires' => [] },
      'submission' => { 'id' => 42, 'language' => language, 'source' => { 'inline' => '', 'filename' => 'main.src' } },
      'language' => { 'name' => language, 'pretty_name' => 'L', 'exec_filename' => exec_filename, 'need_cg' => need_cg, 'process_limit' => process_limit,
                      'isolate_options' => isolate_options.split, 'input_redirect' => CafeJudge::LanguageProfile.for(language).input_redirect,
                      'compile_timeout_s' => 10, 'compile_wall_s' => 21 },
      'dataset' => { 'id' => 1, 'problem_id' => 1, 'problem_name' => 'p', 'time_limit' => time_limit, 'cpu_kill_s' => cpu_kill_s,
                     'wall_limit_s' => wall_limit_s, 'memory_limit' => memory_limit, 'network_access' => network_access,
                     'evaluation_type' => evaluation_type, 'score_type' => 'sum', 'compilation_type' => 'self_contained',
                     'main_filename' => nil, 'initializer_filename' => nil,
                     'testcases' => [{ 'id' => 7, 'num' => 1, 'code_name' => 'add_1', 'group' => 1, 'weight' => 1 }] })
  end

  def evaluator(stdout: "3\n", answer: "3\n", meta: CLEAN, err: "OK\n", language: 'cpp', isolate_options: '', need_cg: false, process_limit: 1,
                exec_filename: 'a.out', time_limit: 1.0, cpu_kill_s: 1.2, wall_limit_s: 3.0, memory_limit: 256,
                network_access: false, network_gate: gate(proven: true), evaluation_type: 'default', checker_file: nil,
                host_options: {}, host_process_limits: nil, on_run: nil)
    File.write(@paths.answer_file, answer)
    @isolate = FakeIsolate.new(stdout: stdout, meta: meta, err: err, on_run: on_run)
    @gate = network_gate
    host = CafeJudge::HostConfig.from_hash({ isolate_path: '/usr/local/bin/isolate', isolate_options: host_options,
                                             process_limits: host_process_limits },
                                           builtin_checker_dir: Rails.root.join('lib/checker'))
    workspace = CafeJudge::Workspace.new(run_bin_dir: @dir + 'bin', data_dir: @dir + 'data', checker_file: checker_file,
                                         testcases: { 7 => @paths })
    env = envelope(language: language, isolate_options: isolate_options, need_cg: need_cg, process_limit: process_limit,
                   exec_filename: exec_filename,
                   time_limit: time_limit, cpu_kill_s: cpu_kill_s, wall_limit_s: wall_limit_s, memory_limit: memory_limit,
                   network_access: network_access, evaluation_type: evaluation_type)
    CafeJudge::Evaluator.new(envelope: env, host: host, workspace: workspace, box_id: 99, isolate: @isolate,
                             network_gate: network_gate)
  end

  def stopped(meta) = evaluator(stdout: nil, meta: meta).run_testcase(@tc)

  # ---- the run ----

  test 'clean exit, correct output' do
    r = evaluator(stdout: "3\n", answer: "3\n").run_testcase(@tc)
    assert_nil r.isolate_status
    assert_equal :correct, r.fields[:result]
    assert_equal %i[memory result result_text score time], r.fields.keys.sort
  end

  test 'clean exit: the fields from the meta and the checker, in the order they are written' do
    r = evaluator(stdout: "4\n").run_testcase(@tc)
    assert_equal({ time: BigDecimal('10'), memory: BigDecimal('1234'), result: :wrong, score: BigDecimal('0'), result_text: '' },
                 r.fields)
    assert_equal %i[time memory result score result_text], r.fields.keys
    assert_equal [7, 10, 12], [r.testcase_id, r.cpu_ms, r.wall_ms]
  end

  test 'the limits go to isolate as the envelope gives them' do
    evaluator(time_limit: 0.5, cpu_kill_s: 0.7, wall_limit_s: 2.0, memory_limit: 64).run_testcase(@tc)
    run = @isolate.runs.first
    assert_equal [0.5, 0.7, 2.0, 64], [run.time_limit, run.cpu_kill, run.wall_limit, run.mem_limit]
  end

  test 'the program, its mounts, its meta file, then the chmod of the output; the box is set up and cleaned once' do
    evaluator(need_cg: true).run_testcase(@tc)
    run = @isolate.runs.first
    assert_equal '/mybin/a.out 7', run.prog
    assert_equal({ '/input': @paths.input_dir, '/data': @dir + 'data', '/mybin': @dir + 'bin' }, run.input)
    assert_equal({ '/output': @paths.output_dir }, run.output)
    assert_equal [@paths.meta_file, true], [run.meta, run.cg]
    chmod = @isolate.chmods.first
    assert_equal ['/usr/bin/chmod 0666 /output/stdout.txt', { '/output': @paths.output_dir }, nil, true],
                 [chmod.prog, chmod.output, chmod.meta, chmod.cg]
    assert_equal [1, 1], [@isolate.setups, @isolate.cleanups]
    assert_equal "OK\n", File.read(@paths.stderr_file), "isolate's stderr is kept"
  end

  test 'a run that raises still cleans the box up' do
    assert_raises(Errno::EIO) { evaluator(on_run: -> { raise Errno::EIO }).run_testcase(@tc) }
    assert_equal [1, 1], [@isolate.setups, @isolate.cleanups]
    assert_not @paths.stderr_file.exist?
  end

  test 'the run options: the language part, then the host part, the output, stdin and stderr, the output cap' do
    ev = evaluator(language: 'java', isolate_options: '-d /etc/alternatives', process_limit: 256,
                   host_options: { java: '-d /etc/java-21-openjdk' })
    assert_equal ['-E', 'PATH', '--dir=/dev=', '--dir=/dev:dev:norec', '--dir=/dev/shm:tmp', '--processes=256', '-d /etc/alternatives -d /etc/java-21-openjdk',
                  '-o', '/output/stdout.txt', '--stderr-to-stdout', '-i', '/input/input.txt', '-f 50000'], ev.run_isolate_args
    assert_equal ['-E', 'PATH', '--dir=/dev=', '--dir=/dev:dev:norec', '--dir=/dev/shm:tmp', '--processes=1', '', '-o', '/output/stdout.txt', '--stderr-to-stdout', '-i', '/input/input.txt',
                  '-f 50000'], evaluator.run_isolate_args, 'no options at all: still one (empty) element'
  end

  test "the run box holds as many processes as the envelope says, or as the host says for that language" do
    assert_includes evaluator(process_limit: 64).run_isolate_args, '--processes=64'
    args = evaluator(language: 'java', process_limit: 256, host_process_limits: { java: 512, go: 300 }).run_isolate_args
    assert_equal ['--processes=512'], args.grep(/processes/), "the host's number replaces the language's"
    args = evaluator(language: 'cpp', process_limit: 1, host_process_limits: { 'java' => 512 }).run_isolate_args
    assert_equal ['--processes=1'], args.grep(/processes/), 'another language keeps its own'
    assert_not_includes args.join(' ').split, '-p', 'never the unlimited form'
  end

  test 'without a usable process limit the run stops before the box is used' do
    [nil, 0, -1, '64', 2.5].each do |bad|
      ev = evaluator(process_limit: bad)
      err = assert_raises(CafeJudge::Error, bad.inspect) { ev.run_testcase(@tc) }
      assert_match(/process limit of cpp/, err.message)
      assert_equal [], @isolate.runs, bad.inspect
    end
    [0, 'many', true].each do |bad|
      ev = evaluator(process_limit: 1, host_process_limits: { cpp: bad })
      assert_raises(CafeJudge::Error, bad.inspect) { ev.run_testcase(@tc) }
      assert_equal [], @isolate.runs, bad.inspect
    end
  end

  test 'digital reads its input file itself: no stdin, no stderr redirect' do
    args = evaluator(language: 'digital', isolate_options: '-d /etc --dir=/tmp:tmp').run_isolate_args
    assert_not_includes args, '-i'
    assert_not_includes args, '--stderr-to-stdout'
  end

  test 'a network dataset adds --share-net once, at run only' do
    ev = evaluator(network_access: true)
    ev.run_testcase(@tc)
    assert_equal 1, @isolate.runs.first.isolate_args.count('--share-net')
    assert_equal ['-E', 'PATH', '--dir=/dev=', '--dir=/dev:dev:norec', '--dir=/dev/shm:tmp', '--processes=1', '', '--share-net', '-o'], @isolate.runs.first.isolate_args.first(9)
    assert_equal [], @isolate.chmods.first.isolate_args
    assert_equal 1, @gate.asked
    assert_not_includes evaluator.run_isolate_args, '--share-net'
  end

  test 'postgres already has --share-net: not added twice' do
    args = evaluator(language: 'postgres', isolate_options: '--share-net').run_isolate_args(network: true)
    assert_equal 1, args.join(' ').scan('--share-net').size
  end

  test 'a network dataset with an unproven gate raises before the box is set up' do
    ev = evaluator(network_access: true, network_gate: gate(proven: false))
    err = assert_raises(CafeJudge::Error) { ev.run_testcase(@tc) }
    assert_equal :net_gate_missing, err.failure_class
    assert_match(/does not allow network access for submissions/, err.message)
    assert_equal 'The grader is not set up for problems that need network access. Please tell the staff.', err.message_for_user
    assert_equal 0, @isolate.setups
  end

  test 'an ordinary dataset never asks the gate' do
    evaluator(network_gate: gate(proven: false)).run_testcase(@tc)
    assert_equal 0, @gate.asked
  end

  test 'a stale output file from an earlier run is removed before the run' do
    File.write(@paths.output_file, "stale\n")
    r = evaluator.run_testcase(@tc)
    assert_equal false, @isolate.seen_output
    assert_equal :correct, r.fields[:result]
  end

  # ---- the verdict from isolate's meta ----

  test 'XX is a testcase result, with only the message and grader_error' do
    r = evaluator(meta: { 'status' => 'XX', 'message' => 'box broke' }).run_testcase(@tc)
    assert_equal 'XX', r.isolate_status
    assert_equal({ isolate_message: 'box broke', result: :grader_error }, r.fields)
  end

  test 'TO by wall clock stores the wall time and the note' do
    r = stopped({ 'status' => 'TO', 'message' => 'Time limit exceeded (wall clock)', 'time' => BigDecimal('0.003'),
                  'time-wall' => BigDecimal('3.1'), 'max-rss' => BigDecimal('100') })
    assert_equal 'TO', r.isolate_status
    assert_equal({ time: BigDecimal('3100'), memory: BigDecimal('100'), isolate_message: 'Time limit exceeded (wall clock)',
                   result: :time_limit, result_text: 'wall clock limit reached: the program was waiting, not computing' }, r.fields)
    assert_equal [3, 3100], [r.cpu_ms, r.wall_ms]
  end

  test 'TO by CPU has no note' do
    r = stopped({ 'status' => 'TO', 'message' => 'Time limit exceeded', 'time' => BigDecimal('1.107'),
                  'time-wall' => BigDecimal('2.6'), 'max-rss' => BigDecimal('100') })
    assert_equal({ time: BigDecimal('1107'), memory: BigDecimal('100'), isolate_message: 'Time limit exceeded',
                   result: :time_limit, result_text: nil }, r.fields)
  end

  test 'SG and RE are crashes' do
    %w[SG RE].each do |status|
      r = stopped({ 'status' => status, 'message' => 'm', 'time' => BigDecimal('0.05'), 'max-rss' => BigDecimal('9') })
      assert_equal status, r.isolate_status
      assert_equal({ time: BigDecimal('50'), memory: BigDecimal('9'), isolate_message: 'm', result: :crash }, r.fields)
    end
    r = stopped({ 'status' => 'SG', 'message' => 'n', 'time-wall' => BigDecimal('0.4') })
    assert_equal [BigDecimal('400'), nil], r.fields.values_at(:time, :memory), 'no CPU time: the wall time'
    assert_equal 0, stopped({ 'status' => 'SG', 'message' => 'n' }).fields[:time], 'neither: 0'
  end

  test 'any other status is an unknown error' do
    r = stopped({ 'status' => 'ZZ', 'message' => 'odd', 'time' => BigDecimal('0.2') })
    assert_equal({ time: BigDecimal('200'), memory: nil, isolate_message: 'odd', result: :unknown_error }, r.fields)
  end

  test 'a stopped run never reaches the checker' do
    r = evaluator(stdout: nil, meta: { 'status' => 'RE', 'message' => 'm' }, evaluation_type: 'custom_testlib').run_testcase(@tc)
    assert_equal :crash, r.fields[:result], 'no CafeJudge::Error for the missing checker file'
  end

  # ---- the checker's part ----

  def custom_checker(body)
    file = @dir + 'checker (1)'
    File.write(file, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, file)
    file
  end

  test 'the checker comment is cut to 250 characters' do
    checker = custom_checker("echo 0.5; printf '#{'c' * 300}' >&2")
    r = evaluator(evaluation_type: 'custom_testlib', checker_file: checker).run_testcase(@tc)
    assert_equal "#{'c' * 247}...", r.fields[:result_text]
    assert_equal [:partial, '0.5'], r.fields.values_at(:result, :score), 'the raw score: the sink clamps it'
  end

  test 'an uploaded checker runs after the run box is cleaned: the same box, set up again without cgroups' do
    checker = custom_checker('echo 0.5; echo half >&2')
    r = evaluator(evaluation_type: 'custom_testlib', checker_file: checker, need_cg: true).run_testcase(@tc)
    assert_equal [:partial, '0.5', 'half'], r.fields.values_at(:result, :score, :result_text)
    assert_equal [[:setup, true], [:run, '/mybin/a.out'], [:run, '/usr/bin/chmod'], [:cleanup, true],
                  [:setup, false], [:run, '/cj/checker/checker\\'], [:cleanup, false]], @isolate.events
    assert_equal({}, @isolate.checks.first.output, 'nothing of the host is writable from the checker box')
    assert_equal 1, @isolate.runs.size, 'the program ran once'
  end

  test 'a built-in comparison never sets up the box again' do
    evaluator(evaluation_type: 'default').run_testcase(@tc)
    assert_equal [1, 1, []], [@isolate.setups, @isolate.cleanups, @isolate.checks]
  end

  test 'a custom type without its checker file raises CafeJudge::Error after the run' do
    err = assert_raises(CafeJudge::Error) { evaluator(evaluation_type: 'custom_cafe').run_testcase(@tc) }
    assert_equal 'Checker file does not exists', err.message
    assert_equal [1, 1], [@isolate.setups, @isolate.cleanups]
  end
end
