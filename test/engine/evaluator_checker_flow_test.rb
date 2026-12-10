require 'test_helper'
require 'tmpdir'
require_relative '../support/checker_box_on_host'

# The grading path the unit tests never crossed: the app's Evaluator#execute
# preparing the judge directories and running a testcase through the library
# (CafeJudge::Evaluator), which hands the output to CafeJudge::Checker for the
# compare. Only the sandbox (CafeJudge::Isolate) and the two network fetches
# (dataset files, compiled binary) are replaced by minimal fakes; the judge
# directory layout, the real `diff`, and the Evaluation row are the
# production code. Regression guard for the 2026-08-30 outage (rev 2045
# deleted stdout.txt in the shared prepare_testcase_directory, which the
# checker re-ran after the program had written it): on that code this test
# fails with
#   RuntimeError: Output file [...]/stdout.txt does not exists
# and CI has no isolate, so nothing else would have.
class EvaluatorCheckerFlowTest < ActiveSupport::TestCase
  setup do
    @judge_dir = Dir.mktmpdir('judge-flow-')
    @worker_conf = Rails.configuration.worker
    @orig_judge_path = @worker_conf[:directory][:judge_path]
    @worker_conf[:directory][:judge_path] = @judge_dir
    @sub = submissions(:add1_by_admin)
    @tc  = testcases(:tc_add_1)
  end

  teardown do
    @worker_conf[:directory][:judge_path] = @orig_judge_path
    FileUtils.rm_rf(@judge_dir)
  end

  # A sandbox that "runs" the program by writing program_stdout where isolate
  # would have (the host dir bound to /output) and reports a clean run; it
  # remembers the isolate args of each program run. An uploaded checker (a
  # program under /cj/) really runs, on the host (CheckerBoxOnHost).
  class FakeBox
    attr_reader :seen_args

    def initialize(program_stdout)
      @program_stdout = program_stdout
      @seen_args = []
    end

    def setup(_cg = false) = nil
    def cleanup(_cg = false) = nil

    def run(prog, output: {}, isolate_args: [], bound: nil, **kw)
      return ['', '', nil, {}] if prog.start_with?('/usr/bin/chmod')   # the post-run chmod step
      return CheckerBoxOnHost.execute(prog, output: output, isolate_args: isolate_args, **kw) if prog.start_with?('/cj/')

      @seen_args << isolate_args
      File.write(Pathname.new(output.values.first.to_s) + 'stdout.txt', @program_stdout)
      ['', "OK (0.010 sec real, 0.012 sec wall)\n", nil,
       {'time' => 0.01, 'time-wall' => 0.012, 'max-rss' => 1234, 'exitcode' => 0}]
    end
  end

  # An Evaluator whose box is a FakeBox, and whose downloads leave the
  # testcase files where download_dataset would have. Everything else is the
  # real class and the real library.
  def evaluator_with_fake_sandbox(program_stdout:)
    ev = Evaluator.new('test-worker', 7)
    box = FakeBox.new(program_stdout)
    ev.define_singleton_method(:seen_args) { box.seen_args }
    ev.define_singleton_method(:execute) do |*args, **kw|
      CafeJudge::Isolate.stub(:new, ->(**) { box }) { super(*args, **kw) }
    end
    ev.define_singleton_method(:prepare_executable) do
      @mybin_path = @bin_path + @box_id.to_s
      @mybin_path.mkpath
    end
    ev.define_singleton_method(:prepare_worker_dataset) do |dataset, _type|
      dataset.testcases.each do |t|
        prepare_testcase_directory(nil, t)
        File.write(@input_file, t.input)
        File.write(@ans_file, t.sol)
      end
    end
    ev
  end

  def evaluation
    Evaluation.find_by!(submission: @sub, testcase: @tc)
  end

  test 'a correct program output survives the checker re-prepare and is judged correct' do
    result = evaluator_with_fake_sandbox(program_stdout: @tc.sol).execute(@sub, @tc)

    assert_equal :success, result.status, "evaluator reported #{result.to_h}"
    assert_equal 'correct', evaluation.result
    stdout = Pathname.new(@judge_dir).join('isolate_submission', @sub.id.to_s, @tc.get_name_for_dir, 'output', 'stdout.txt')
    assert_path_exists stdout, 'the program output must still be on disk after the compare'
    assert_equal @tc.sol, File.read(stdout)
  end

  test 'a wrong program output is judged wrong by the real diff, not by the fake' do
    evaluator_with_fake_sandbox(program_stdout: "999\n").execute(@sub, @tc)

    assert_equal 'wrong', evaluation.result
  end

  # A rejudge while this testcase ran: the new chain owns the row now, so the
  # old chain's result is dropped and its job reports the supersede.
  test 'an evaluate job of a superseded chain writes no evaluation' do
    old_chain = Job.create!(job_type: :compile, arg: @sub.id, status: :success)
    Evaluation.where(submission: @sub).delete_all
    @sub.add_judge_job(@tc.dataset)

    result = evaluator_with_fake_sandbox(program_stdout: @tc.sol).execute(@sub, @tc, chain_id: old_chain.id)

    assert_equal :error, result.status
    assert_equal 'superseded by rejudge', result.result_description
    assert_nil Evaluation.find_by(submission: @sub, testcase: @tc)
  end

  test 'an evaluate job of the current chain writes its evaluation' do
    chain = Job.create!(job_type: :compile, arg: @sub.id, status: :success)
    result = evaluator_with_fake_sandbox(program_stdout: @tc.sol).execute(@sub, @tc, chain_id: chain.id)

    assert_equal :success, result.status
    assert_equal 'correct', evaluation.result
    assert_equal 1, Evaluation.where(submission: @sub, testcase: @tc).count
  end

  # A custom checker that never returns used to hold the grader box, and the
  # job, forever (Open3.capture3 has no bound). Now that testcase alone is a
  # grader error and the evaluate job completes — in the checker box (its
  # wall limit) and, with `checker_sandbox: false`, on the host (BoundedRun).
  test 'a checker that hangs is cut off at the bound and marks only this testcase' do
    @worker_conf[:limits] = {checker_timeout: 1}
    dataset = @tc.dataset
    dataset.update!(evaluation_type: :custom_testlib)
    dataset.checker.attach(io: StringIO.new(''), filename: 'checker')
    ev = evaluator_with_fake_sandbox(program_stdout: @tc.sol)
    ev.define_singleton_method(:prepare_executable) do
      @mybin_path = @bin_path + @box_id.to_s
      @mybin_path.mkpath
      File.write(@prob_checker_file, "#!/bin/sh\nsleep 30\n")
      File.chmod(0o755, @prob_checker_file)
    end

    result = ev.execute(@sub, @tc)

    assert_equal :success, result.status, 'the evaluate job itself completes'
    assert_equal 'grader_error', evaluation.result
    assert_equal '(cafe-checker) checker timed out after 1 s', evaluation.result_text

    @worker_conf[:checker_sandbox] = false
    Evaluation.where(submission: @sub).delete_all
    assert_equal :success, ev.execute(@sub, @tc).status
    assert_equal ['grader_error', '(cafe-checker) checker timed out after 1 s'], [evaluation.result, evaluation.result_text]
  ensure
    @worker_conf.delete(:limits)
    @worker_conf.delete(:checker_sandbox)
  end

  # --- the network gate ---

  # an Evaluator whose box records the isolate args of the program run
  def recording_evaluator
    evaluator_with_fake_sandbox(program_stdout: @tc.sol)
  end

  test 'a network dataset on a host with no proven gate is a grader error and runs nothing' do
    @tc.dataset.update_columns(network_access: true)
    ev = recording_evaluator
    LegacyHost::NetworkGate.stub(:gate_proven?, false) do
      error = assert_raises(GraderError) { ev.execute(@sub, @tc) }
      assert_equal 'The grader is not set up for problems that need network access. Please tell the staff.', error.message_for_user
      assert_match(/engine:netgate/, error.message)
      assert_equal @sub.id, error.submission_id
    end
    assert_empty ev.seen_args
  end

  test 'a network dataset on a host with a proven gate runs with --share-net' do
    @tc.dataset.update_columns(network_access: true)
    ev = recording_evaluator
    LegacyHost::NetworkGate.stub(:gate_proven?, true) { ev.execute(@sub, @tc) }
    assert_includes ev.seen_args.last.join(' '), '--share-net'
  end

  test 'a database without the network_access column still grades (no NoMethodError)' do
    ds = @tc.dataset
    ds.define_singleton_method(:has_attribute?) { |name| name.to_s == 'network_access' ? false : super(name) }
    ds.define_singleton_method(:network_access?) { raise NoMethodError, 'network_access?' }
    ev = recording_evaluator
    LegacyHost::NetworkGate.stub(:gate_proven?, ->(**) { flunk 'the gate must not be asked' }) { ev.execute(@sub, @tc) }
    assert_not_includes ev.seen_args.last.join(' '), '--share-net'
  end

  test 'an ordinary dataset runs without --share-net and never asks about the gate' do
    ev = recording_evaluator
    LegacyHost::NetworkGate.stub(:gate_proven?, ->(**) { flunk 'the gate must not be asked' }) { ev.execute(@sub, @tc) }
    assert_not_includes ev.seen_args.last.join(' '), '--share-net'
  end

  test 'an output that is not a regular file is judged wrong' do
    ev = evaluator_with_fake_sandbox(program_stdout: '')
    ev.define_singleton_method(:run_isolate) do |prog, **_opts|
      next ['', '', nil, {}] if prog.start_with?('/usr/bin/chmod')
      FileUtils.rm_f(@output_file)
      File.symlink(@ans_file, @output_file)
      ['', "OK (0.010 sec real, 0.012 sec wall)\n", nil,
       {'time' => 0.01, 'time-wall' => 0.012, 'max-rss' => 1234, 'exitcode' => 0}]
    end
    ev.execute(@sub, @tc)

    assert_equal 'wrong', evaluation.result
  end
end
