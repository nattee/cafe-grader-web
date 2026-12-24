require 'test_helper'
require 'tmpdir'
require_relative '../../support/checker_box_on_host'

# CafeJudge::Checker: the argv of each evaluation type, and what the
# comparison's output becomes, on real programs (diff, shell scripts as
# uploaded checkers) in a temp workspace. The same through the legacy
# adapter, per type and with the Evaluation columns, is pinned in
# test/engine/evaluate_pin_test.rb.
#
# Regression guard for the argv-order trap: CMS invokes its checker as
# (input, correct, USER) (cms/grading/steps/trusted.py), while cafe's
# custom_testlib evaluator (named custom_cms until rev 2047) follows the
# testlib/Codeforces order (input, USER, correct). cms_comparator exists
# specifically to match CMS's own order for tasks imported from CMS,
# without disturbing custom_testlib for the cafe problems that depend on
# its order (every deployed one, verified 2026-08-29/30).
class CafeJudgeCheckerTest < ActiveSupport::TestCase
  Testcase = Struct.new(:id, :num)

  setup do
    @dir = Pathname.new(Dir.mktmpdir('cafe-judge-checker-'))
    (@dir + 'input').mkpath
    (@dir + 'output').mkpath
    @paths = CafeJudge::TestcasePaths.new(input_dir: @dir + 'input', input_file: @dir + 'input/input.txt',
                                          answer_file: @dir + 'answer.txt', output_dir: @dir + 'output',
                                          output_file: @dir + 'output/stdout.txt')
    File.write(@paths.input_file, "1 2\n")
    File.write(@paths.answer_file, "3\n")
    @tc = Testcase.new(7, 3)
  end

  teardown { FileUtils.rm_rf(@dir) }

  def envelope(evaluation_type, language: 'cpp')
    CafeJudge::Envelope.new(
      'protocol' => 1, 'job' => { 'kind' => 'grade', 'requires' => [] },
      'submission' => { 'id' => 42, 'language' => language, 'source' => { 'inline' => '', 'filename' => 'a.cpp' } },
      'language' => { 'name' => language, 'pretty_name' => 'L', 'exec_filename' => 'a.out', 'need_cg' => false, 'process_limit' => 1, 'compile_process_limit' => 64,
                      'isolate_options' => '', 'compile_timeout_s' => 10, 'compile_wall_s' => 21 },
      'dataset' => { 'id' => 1, 'problem_id' => 1, 'problem_name' => 'p', 'time_limit' => 1, 'cpu_kill_s' => 1.2,
                     'wall_limit_s' => 3, 'memory_limit' => 64, 'network_access' => false, 'evaluation_type' => evaluation_type,
                     'score_type' => 'sum', 'compilation_type' => 'self_contained', 'main_filename' => nil,
                     'initializer_filename' => nil,
                     'testcases' => [{ 'id' => 7, 'num' => 3, 'code_name' => nil, 'group' => 1, 'weight' => 1 }] })
  end

  def checker(evaluation_type = 'default', checker_file: 'CHECKER', timeout: nil, language: 'cpp')
    host = CafeJudge::HostConfig.from_hash({ limits: { checker_timeout: timeout }.compact }, builtin_checker_dir: '/builtin')
    workspace = CafeJudge::Workspace.new(checker_file: checker_file && Pathname.new(checker_file), testcases: { 7 => @paths })
    CafeJudge::Checker.new(envelope: envelope(evaluation_type, language: language), host: host, workspace: workspace)
  end

  # an uploaded checker: a shell script named like an upload with a space
  def script(body)
    file = @dir + 'checker (1)'
    File.write(file, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, file)
    file.to_s
  end

  def output(text) = File.write(@paths.output_file, text)

  # ---- argv ----

  test 'cms_comparator orders argv as input, correct, user (CMS-native)' do
    cmd = checker.check_command('cms_comparator', 'INPUT', 'OUTPUT', 'ANS')
    assert_equal %w[CHECKER INPUT ANS OUTPUT], cmd
  end

  test 'custom_testlib keeps the testlib argv order: input, user, correct' do
    cmd = checker.check_command('custom_testlib', 'INPUT', 'OUTPUT', 'ANS')
    assert_equal %w[CHECKER INPUT OUTPUT ANS], cmd
  end

  test 'custom_testlib_raw uses the same argv order as custom_testlib' do
    cmd = checker.check_command('custom_testlib_raw', 'INPUT', 'OUTPUT', 'ANS')
    assert_equal %w[CHECKER INPUT OUTPUT ANS], cmd
  end

  # Issue #49: the checker keeps its uploaded filename on the judge host, and
  # "checker (1)" inside a shell command string was parsed by the shell. The
  # argv form hands the name to exec untouched.
  test 'a checker filename with a space and parentheses survives as one argv element' do
    cmd = checker(checker_file: '/judge/dsid_7/checker/checker (1)').check_command('custom_testlib', 'INPUT', 'OUTPUT', 'ANS')
    assert_equal ['/judge/dsid_7/checker/checker (1)', 'INPUT', 'OUTPUT', 'ANS'], cmd
  end

  test 'such a checker actually runs: the argv reaches exec without a shell' do
    file = script('echo "$2|$3"')
    out, _err, status = Open3.capture3(*checker(checker_file: file).check_command('cms_comparator', 'in.txt', 'out.txt', 'ans.txt'))
    assert status.success?
    assert_equal "ans.txt|out.txt\n", out
  end

  test 'custom_cafe passes language, testcase number and the trailing 10 as strings' do
    c = checker
    c.instance_variable_set(:@testcase, @tc)
    assert_equal %w[CHECKER cpp 3 INPUT OUTPUT ANS 10], c.check_command('custom_cafe', 'INPUT', 'OUTPUT', 'ANS')
  end

  test 'the built-in diff evaluators are argv too, with Pathname arguments stringified' do
    c = checker
    cmd = c.check_command('default', Pathname.new('IN'), Pathname.new('OUT'), Pathname.new('ANS'))
    assert_equal %w[diff -q -b -B -Z OUT ANS], cmd
    assert_equal %w[diff -q OUT ANS], c.check_command('exact', 'IN', 'OUT', 'ANS')
    assert_equal [], c.check_command('no_check', 'IN', 'OUT', 'ANS')
  end

  test "the two built-in scripts come from the host's checker directory" do
    c = checker
    assert_equal %w[/builtin/relative.rb IN OUT ANS], c.check_command('relative', 'IN', 'OUT', 'ANS')
    assert_equal %w[/builtin/postgres_checker.rb IN OUT ANS], c.check_command('postgres', 'IN', 'OUT', 'ANS')
  end

  # ---- results, on real programs ----

  test 'default: the real diff on two files, correct and wrong' do
    output("3  \n\n")
    assert_equal CafeJudge::CheckerResult.correct, checker.check(@tc)
    output("4\n")
    assert_equal CafeJudge::CheckerResult.wrong, checker.check(@tc)
  end

  test 'a custom checker that sleeps past the bound is a grader error on this testcase' do
    output("3\n")
    r = checker('custom_testlib', checker_file: script('sleep 30'), timeout: 1).check(@tc)
    assert_equal :grader_error, r.result
    assert_equal '(cafe-checker) checker timed out after 1 s', r.comment
  end

  test 'a custom checker that exits 1 is a grader error with its stderr and status' do
    output("3\n")
    r = checker('custom_testlib', checker_file: script('echo bad >&2; exit 1')).check(@tc)
    assert_equal :grader_error, r.result
    assert r.comment.start_with?("ERROR IN CHECKER!!!\n-- stderr --\nbad\n-- status -- pid ")
  end

  test 'custom_cafe with malformed output is a grader error' do
    output("3\n")
    r = checker('custom_cafe', checker_file: script('echo CORRECT')).check(@tc)
    assert_equal CafeJudge::CheckerResult.grader_error(comment: '(cafe-checker) output from checker is malformed'), r
  end

  test 'custom_cafe gets the language and the testcase number' do
    output("3\n")
    r = checker('custom_cafe', checker_file: script('[ "$1 $2 $6" = "python 3 10" ] && echo "COMMENT:ok" && echo 7'),
                language: 'python').check(@tc)
    assert_equal [:partial, BigDecimal('0.7'), 'ok'], [r.result, r.score, r.comment]
  end

  test 'output that is not valid UTF-8 is parsed after the invalid bytes become U+FFFD; valid output is unchanged' do
    c = checker
    status = Struct.new(:exitstatus).new(0)
    bad = "COMMENT:caf\xFF\n5\n".dup.force_encoding(Encoding::UTF_8)
    assert_equal CafeJudge::CheckerResult.partial(score: BigDecimal('0.5'), comment: "caf\uFFFD"), c.process_result('custom_cafe', bad, '', status)
    assert_equal [:partial, '0.5', "x\uFFFD"],
                 c.process_result('custom_testlib', "0.5\n", "x\xFF\n".dup.force_encoding(Encoding::UTF_8), status).to_a
    assert_equal [:partial, '0.5', 'ทดสอบ'], c.process_result('custom_testlib', "0.5\n", "ทดสอบ\n", status).to_a
  end

  test 'custom_testlib_raw: a raw negative score' do
    output("3\n")
    r = checker('custom_testlib_raw', checker_file: script('echo -3.5')).check(@tc)
    assert_equal [:partial, BigDecimal('-3.5'), nil], [r.result, r.score, r.comment]
  end

  test 'custom_testlib: the score is the raw text of stdout (the sink stores and clamps it)' do
    output("3\n")
    r = checker('custom_testlib', checker_file: script('echo 0.25; echo "  quarter  " >&2')).check(@tc)
    assert_equal [:partial, '0.25', 'quarter'], [r.result, r.score, r.comment]
    r = checker('custom_testlib', checker_file: script("echo 1; printf '\\342\\200\\203' >&2")).check(@tc)
    assert_equal [:correct, nil], [r.result, r.comment], 'a comment of Unicode spaces is no comment'
  end

  # ---- an output that is not a regular file ----

  test 'output that is not a regular file is a wrong answer and no checker runs' do
    marker = @dir + 'ran'
    file = script("touch '#{marker}'; echo 1")
    scratch = @dir + 'scratch.txt'
    File.write(scratch, "3\n")
    plants = [->(out) { File.symlink(scratch, out) }, ->(out) { File.symlink(@dir + 'gone', out) },
              ->(out) { File.mkfifo(out) }, ->(out) { Dir.mkdir(out) }]
    plants.each_with_index do |plant, i|
      FileUtils.rm_rf(@paths.output_file)
      plant.call(@paths.output_file)
      %w[default custom_testlib].each do |type|
        r = checker(type, checker_file: file).check(@tc)
        assert_equal CafeJudge::CheckerResult.wrong(comment: 'output is not a regular file'), r, "#{i} #{type}"
      end
    end
    assert_not marker.exist?, 'no checker ran'
  end

  test 'output that is not a regular file: no checker box is set up' do
    c = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n")
    out = c.workspace.testcases[7].output_file
    File.delete(out)
    File.write(@dir + 'scratch.txt', "3\n")
    File.symlink(@dir + 'scratch.txt', out)
    assert_equal :wrong, c.check(@tc).result
    assert_empty @isolate.calls
  end

  # ---- errors ----

  test 'a custom type without its checker file raises CafeJudge::Error' do
    output("3\n")
    [nil, (@dir + 'missing').to_s].each do |file|
      error = assert_raises(CafeJudge::Error) { checker('custom_testlib', checker_file: file).check(@tc) }
      assert_equal ['Checker file does not exists', 'Checker file does not exists', true, true],
                   [error.message, error.message_for_user, error.end_job, error.update_submission]
    end
  end

  test 'a missing output or answer file is a plain RuntimeError' do
    error = assert_raises(RuntimeError) { checker.check(@tc) }
    assert_instance_of RuntimeError, error
    assert_equal "Output file [#{@paths.output_file}] does not exists", error.message
    output("3\n")
    File.delete(@paths.answer_file)
    assert_equal "Answer file [#{@paths.answer_file}] does not exists", assert_raises(RuntimeError) { checker.check(@tc) }.message
  end

  # ---- the checker box: uploaded checkers inside isolate ----
  #
  # The box is CheckerBoxOnHost: it runs the real script on the host with
  # the /cj/... paths mapped back to what is mounted there.

  # The legacy layout: <tc>/input/input.txt and <tc>/answer.txt; the output
  # in <case>/output, the checker alone in its directory.
  def box_paths
    tc = @dir + 'problem/7'
    (tc + 'input').mkpath
    (@dir + 'sub/case_3/output').mkpath
    (@dir + 'ds/checker').mkpath
    File.write(tc + 'input/input.txt', "1 2\n")
    File.write(tc + 'answer.txt', "3\n")
    CafeJudge::TestcasePaths.new(input_dir: tc + 'input', input_file: tc + 'input/input.txt', answer_file: tc + 'answer.txt',
                                 case_dir: @dir + 'sub/case_3', output_dir: @dir + 'sub/case_3/output',
                                 output_file: @dir + 'sub/case_3/output/stdout.txt',
                                 meta_file: @dir + 'sub/case_3/meta.txt', stderr_file: @dir + 'sub/case_3/stderr.txt')
  end

  def sandboxed_checker(evaluation_type, script: nil, name: 'checker', box_meta: nil, host: {}, language: 'cpp')
    paths = box_paths
    File.write(paths.output_file, "3\n")
    file = @dir + 'ds/checker' + name
    if script
      File.write(file, script)
      File.chmod(0o755, file)
    end
    @isolate = CheckerBoxOnHost.new(meta: box_meta)
    workspace = CafeJudge::Workspace.new(checker_file: file, testcases: { 7 => paths })
    CafeJudge::Checker.new(envelope: envelope(evaluation_type, language: language),
                           host: CafeJudge::HostConfig.from_hash(host, builtin_checker_dir: Rails.root.join('lib/checker')),
                           workspace: workspace, isolate: @isolate)
  end

  test 'the uploaded types are the four that run a staff program' do
    assert_equal %w[custom_cafe custom_testlib custom_testlib_raw cms_comparator], CafeJudge::Checker::UPLOADED_TYPES
  end

  test 'an uploaded checker runs in the box with read-only inputs' do
    result = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n").check(@tc)
    assert_equal :correct, result.result
    run = @isolate.runs.first
    assert_equal %w[/cj/checker/checker /cj/tc/input/input.txt /cj/out/stdout.txt /cj/tc/answer.txt], run.prog.shellsplit
    assert_equal({ '/cj/tc': @dir + 'problem/7', '/cj/out': @dir + 'sub/case_3/output', '/cj/checker': @dir + 'ds/checker' },
                 run.input, 'read-only: the testcase, the output, the checker')
    assert_equal({}, run.output, 'nothing of the host is writable from the box')
    assert_equal ['-s', '--processes=64', '-E', 'PATH', '-E', 'LANG', '-E', 'LC_ALL', '-E', 'LC_CTYPE',
                  '--env=OPENBLAS_NUM_THREADS=1', '--env=OMP_NUM_THREADS=1', '-d', '/etc/alternatives:maybe',
                  '--dir=/dev=', '--dir=/dev:dev:norec', '--dir=/dev/shm:tmp', '-f 50000'], run.isolate_args
    refute_includes run.isolate_args.join(' '), '--share-net'
    refute_match(/(\A| )-[or] /, run.isolate_args.join(' '), 'stdout and stderr through isolate, not into a file')
    assert_equal [30, 30, 30, 2048, false, 40, 262_144],
                 [run.wall_limit, run.time_limit, run.cpu_kill, run.mem_limit, run.cg, run.bound, run.max_output]
    assert_equal @dir + 'sub/case_3/check_meta.txt', run.meta
    assert_equal [[:setup, false], [:run, run.prog], [:cleanup, false]], @isolate.calls
  end

  test 'cms_comparator keeps its argument order in the box' do
    result = sandboxed_checker('cms_comparator', script: "#!/bin/sh\necho 1\n").check(@tc)
    assert_equal %w[/cj/checker/checker /cj/tc/input/input.txt /cj/tc/answer.txt /cj/out/stdout.txt], @isolate.runs.first.prog.shellsplit
    assert_equal :correct, result.result
  end

  test 'custom_testlib_raw keeps the testlib order and reads a raw score' do
    result = sandboxed_checker('custom_testlib_raw', script: "#!/bin/sh\necho -3.5; echo raw >&2\n").check(@tc)
    assert_equal %w[/cj/checker/checker /cj/tc/input/input.txt /cj/out/stdout.txt /cj/tc/answer.txt], @isolate.runs.first.prog.shellsplit
    assert_equal [:partial, BigDecimal('-3.5'), 'raw'], [result.result, result.score, result.comment]
  end

  test 'custom_cafe passes language, testcase number and 10' do
    result = sandboxed_checker('custom_cafe', language: 'python',
                                              script: "#!/bin/sh\n[ \"$1 $2 $6\" = 'python 3 10' ] && echo 'COMMENT:ok' && echo 7\n").check(@tc)
    assert_equal %w[/cj/checker/checker python 3 /cj/tc/input/input.txt /cj/out/stdout.txt /cj/tc/answer.txt 10],
                 @isolate.runs.first.prog.shellsplit
    assert_equal [:partial, BigDecimal('0.7'), 'ok'], [result.result, result.score, result.comment]
  end

  test 'a checker file name with a space is one argument' do
    result = sandboxed_checker('custom_testlib', name: 'checker (1)', script: "#!/bin/sh\necho 1\n").check(@tc)
    assert_equal ['/cj/checker/checker (1)', '/cj/tc/input/input.txt', '/cj/out/stdout.txt', '/cj/tc/answer.txt'],
                 @isolate.runs.first.prog.shellsplit
    assert_equal :correct, result.result
  end

  test 'the checker reads the files it is given, and its stdout and stderr come back through isolate' do
    script = "#!/bin/sh\n[ \"$(cat \"$2\")\" = \"$(cat \"$3\")\" ] && echo 0.25 || echo 0\necho '  quarter  ' >&2\n"
    result = sandboxed_checker('custom_testlib', script: script).check(@tc)
    assert_equal [:partial, '0.25', 'quarter'], [result.result, result.score, result.comment]
    assert_not (@dir + 'sub/case_3/check').exist?, 'no result files on the host'
  end

  test 'only the first READ_LIMIT bytes of what the checker prints are kept' do
    limit = CafeJudge::Checker::READ_LIMIT
    script = "#!/bin/sh\necho 0.5\nhead -c #{limit * 4} /dev/zero | tr '\\0' x\nhead -c #{limit * 4} /dev/zero | tr '\\0' y >&2\n"
    c = sandboxed_checker('custom_testlib_raw', script: script)
    seen = nil
    run = @isolate.method(:run)
    @isolate.define_singleton_method(:run) { |prog, **kw| run.call(prog, **kw).tap { |r| seen = r[0, 2].map(&:bytesize) } }
    result = c.check(@tc)
    assert_equal [limit, limit], seen
    assert_equal :partial, result.result
    assert_equal "0.5#{'x' * (limit - 4)}".to_d, result.score, 'the score line and what followed it, up to the limit'
    assert_equal 'y' * limit, result.comment
  end

  test 'the box result is read from what isolate returned, never from a file' do
    c = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n")
    @isolate.define_singleton_method(:run) { |*, **| ["0.75\n", "said\n", nil, { 'exitcode' => 0 }, false] }
    assert_equal [:partial, '0.75', 'said'], c.check(@tc).to_a
  end

  test 'TO in the box is the timeout comment of today' do
    result = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n",
                                                 box_meta: { 'status' => 'TO', 'message' => 'Time limit exceeded' }).check(@tc)
    assert_equal CafeJudge::CheckerResult.grader_error(comment: '(cafe-checker) checker timed out after 30 s'), result
    assert_equal [:setup, :run, :cleanup], @isolate.calls.map(&:first)
  end

  test 'a checker past the box wall limit (configured) is the same timeout' do
    result = sandboxed_checker('custom_testlib', script: "#!/bin/sh\nsleep 30\n", host: { limits: { checker_timeout: 1 } }).check(@tc)
    assert_equal '(cafe-checker) checker timed out after 1 s', result.comment
    assert_equal [1, 1, 1, 11], @isolate.runs.first.to_h.values_at(:time_limit, :cpu_kill, :wall_limit, :bound)
  end

  test 'isolate killed at the outer bound is the same timeout' do
    c = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n")
    @isolate.define_singleton_method(:run) { |*, **| ['', '', nil, {}, true] }
    assert_equal '(cafe-checker) checker timed out after 30 s', c.check(@tc).comment
  end

  test 'XX in the box is a grader_error on this testcase, not a raise' do
    result = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n",
                                                 box_meta: { 'status' => 'XX', 'message' => 'Cannot mount /cj/tc' }).check(@tc)
    assert_equal CafeJudge::CheckerResult.grader_error(comment: '(cafe-checker) sandbox failed: Cannot mount /cj/tc'), result
    assert_equal [:setup, :run, :cleanup], @isolate.calls.map(&:first)
  end

  test 'no meta at all (isolate did not start) is a sandbox failure with its message' do
    c = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n")
    @isolate.define_singleton_method(:run) { |*, **| ['', "sh: 1: /no/isolate: not found\n", nil, {}, false] }
    assert_equal '(cafe-checker) sandbox failed: sh: 1: /no/isolate: not found', c.check(@tc).comment
  end

  test 'exit 3 gives ERROR IN CHECKER with the exit code' do
    result = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho bad >&2; exit 3\n").check(@tc)
    assert_equal CafeJudge::CheckerResult.grader_error(comment: "ERROR IN CHECKER!!!\n-- stderr --\nbad\n-- status -- exit 3"), result
  end

  test 'exit 127 in the box keeps the ERROR IN CHECKER verdict and adds the interpreter hint' do
    result = sandboxed_checker('custom_testlib', script: "#!/bin/sh\nexit 127\n").check(@tc)
    assert_equal :grader_error, result.result
    assert_includes result.comment, "ERROR IN CHECKER!!!\n-- stderr --\n-- status -- exit 127\n"
    assert_includes result.comment, 'engine:langcheck'
    plain = sandboxed_checker('custom_testlib', script: "#!/bin/sh\nexit 3\n").check(@tc)
    refute_includes plain.comment, 'engine:langcheck'
  end

  test 'a checker killed by a signal is ERROR IN CHECKER with the signal' do
    result = sandboxed_checker('custom_testlib', script: "#!/bin/sh\nkill -SEGV $$\n").check(@tc)
    assert_equal "ERROR IN CHECKER!!!\n-- stderr --\n-- status -- signal 11", result.comment
  end

  test 'a rejudge finds no stale meta' do
    c = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n")
    File.write(@dir + 'sub/case_3/check_meta.txt', "status:XX\n")
    seen = nil
    run = @isolate.method(:run)
    @isolate.define_singleton_method(:run) do |prog, **kw|
      seen = File.exist?(kw[:meta])
      run.call(prog, **kw)
    end
    assert_equal :correct, c.check(@tc).result
    assert_equal false, seen
  end

  test 'built-in types never use the box' do
    output = ->(c) { File.write(c.workspace.testcases[7].output_file, "3\n") }
    %w[default exact relative].each do |type|
      c = sandboxed_checker(type)
      output.call(c)
      assert_equal :correct, c.check(@tc).result, type
      assert_empty @isolate.runs, type
      assert_empty @isolate.calls, type
    end
  end

  test 'checker_sandbox: false runs outside as before' do
    c = sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho bad >&2; exit 1\n", host: { checker_sandbox: false })
    result = c.check(@tc)
    assert_empty @isolate.runs
    assert_empty @isolate.calls
    assert_match(/\AERROR IN CHECKER!!!\n-- stderr --\nbad\n-- status -- pid \d+ exit 1\z/, result.comment)
  end

  test 'without a box (no isolate given) an uploaded checker runs on the host' do
    output("3\n")
    assert_equal :correct, checker('custom_testlib', checker_file: script('echo 1')).check(@tc).result
  end

  test 'the host mount for the checker box is appended' do
    sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n",
                                        host: { isolate_options: { checker: '-d /opt/ruby' } }).check(@tc)
    assert_equal ['--dir=/dev/shm:tmp', '-d /opt/ruby', '-f 50000'], @isolate.runs.first.isolate_args.last(3)
  end

  test 'the memory limit comes from limits: checker_memory_mb' do
    sandboxed_checker('custom_testlib', script: "#!/bin/sh\necho 1\n", host: { limits: { checker_memory_mb: 512 } }).check(@tc)
    assert_equal 512, @isolate.runs.first.mem_limit
  end

  test 'a missing checker file still raises before any box is set up' do
    c = sandboxed_checker('custom_testlib')
    assert_raises(CafeJudge::Error) { c.check(@tc) }
    assert_empty @isolate.calls
  end
end
