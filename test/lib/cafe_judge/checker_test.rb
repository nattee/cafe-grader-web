require 'test_helper'
require 'tmpdir'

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
      'language' => { 'name' => language, 'pretty_name' => 'L', 'exec_filename' => 'a.out', 'need_cg' => false,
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
end
