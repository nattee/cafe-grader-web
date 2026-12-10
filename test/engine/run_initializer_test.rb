require 'test_helper'
require 'tmpdir'
require_relative '../support/initializer_box_on_host'

# JudgeBase#run_initializer, the legacy adapter of CafeJudge::InitializerRun:
# what it hands the library (the job's envelope over every testcase of the
# dataset, the directories prepare_* set up, the job's box), and how a
# library error becomes the GraderError of today inside
# prepare_worker_dataset's WorkerDataset transaction. The library itself is
# test/lib/cafe_judge/initializer_run_test.rb.
class RunInitializerTest < ActiveSupport::TestCase
  class Judge
    include JudgeBase

    def download_dataset(dataset, type)
      prepare_dataset_directory(dataset)
      dataset.testcases.each { |tc| prepare_testcase_directory(nil, tc) } if type == :testcases
    end
  end

  WORKER = 4242

  setup do
    @conf = Rails.configuration.worker
    @saved_judge_path = @conf[:directory][:judge_path]
    @judge_dir = Pathname.new(Dir.mktmpdir('run-initializer-'))
    @conf[:directory][:judge_path] = @judge_dir.to_s
    @dataset = datasets(:ds_add)
    @dataset.update!(initializer_filename: 'init.sh')
    @sub = submissions(:add1_by_admin)
    @judge = Judge.new(WORKER, 7)
    @judge.instance_variable_set(:@sub, @sub)
    @judge.prepare_dataset_directory(@dataset)
    @ds_dir = @judge_dir + "isolate_problem/#{@dataset.problem.id}/dsid_#{@dataset.id}"
  end

  teardown do
    @conf[:directory][:judge_path] = @saved_judge_path
    @conf.delete(:limits)
    @conf.delete(:checker_sandbox)
    FileUtils.rm_rf(@judge_dir)
  end

  def write_initializer(script)
    file = @ds_dir + 'initializers/init.sh'
    File.write(file, script)
    File.chmod(0o755, file)
  end

  # InitializerRun.new records its arguments and returns run_with
  def capturing_initializer_run(run_with: -> { })
    seen = {}
    fake = Object.new
    fake.define_singleton_method(:run) { run_with.call }
    CafeJudge::InitializerRun.stub(:new, ->(**kw) { seen.merge!(kw) && fake }) { yield seen }
  end

  test "the library gets the job's submission envelope over every testcase, the prepared directories and the job's box" do
    capturing_initializer_run do |seen|
      @judge.run_initializer(@dataset)
      assert_equal @sub.id, seen[:envelope].submission.id
      assert_equal @dataset.testcases.to_a.map(&:id), seen[:envelope].dataset.testcases.map(&:id), "today's order"
      assert_equal 'init.sh', seen[:envelope].dataset.initializer_filename
      ws = seen[:workspace]
      problem = @judge_dir + "isolate_problem/#{@dataset.problem.id}"
      assert_equal [problem, @ds_dir + 'initializers', @ds_dir + 'initializers/init.sh',
                    @ds_dir + 'initializers/postgresql_config.yml', @ds_dir + 'init_workspace'],
                   [ws.problem_dir, ws.init_dir, ws.init_file, ws.init_config_file, ws.init_work_dir]
      @dataset.testcases.each do |tc|
        assert_equal [problem + tc.id.to_s + 'input/input.txt', problem + tc.id.to_s + 'answer.txt'],
                     ws.testcases.fetch(tc.id).to_h.values_at(:input_file, :answer_file)
      end
      assert_equal 7, seen[:box_id]
    end
  end

  test 'a library error is the GraderError of today, with its message for the student and its flags' do
    error = CafeJudge::Error.new(CafeJudge::InitializerRun::POSTGRES_MESSAGE,
                                 message_for_user: CafeJudge::InitializerRun::POSTGRES_MESSAGE_FOR_USER,
                                 failure_class: :initializer_failed)
    capturing_initializer_run(run_with: -> { raise error }) do
      raised = assert_raises(GraderError) { @judge.run_initializer(@dataset) }
      assert_equal [error.message, error.message_for_user, @sub.id, true, true],
                   [raised.message, raised.message_for_user, raised.submission_id, raised.end_job, raised.update_submission]
    end
  end

  test 'the error rolls the worker dataset back: testcases are not ready, the next job initializes again' do
    error = CafeJudge::Error.new('dataset initializer timed out after 120 s', failure_class: :initializer_failed)
    capturing_initializer_run(run_with: -> { raise error }) do
      assert_raises(GraderError) { @judge.prepare_worker_dataset(@dataset, :all) }
    end
    row = WorkerDataset.find_by(worker_id: WORKER, dataset_id: @dataset.id)
    assert_equal %w[ready created], [row.managers_status, row.testcases_status]
  end

  test 'in the box: the initializer is given the in-box paths of every testcase (real script, fake box)' do
    write_initializer("#!/bin/sh\nprintf '%s\\n' \"$1\" \"$2\" \"$3\"\n")
    box = InitializerBoxOnHost.new
    lines = []
    @judge.define_singleton_method(:judge_log) { |msg, _severity = nil| lines << msg }
    CafeJudge::Isolate.stub(:new, box) { @judge.run_initializer(@dataset) }
    argv = box.runs.first.prog.shellsplit
    json = JSON.parse(argv[1])
    @dataset.testcases.each do |tc|
      assert_equal({ 'inp_file' => "/cj/problem/#{tc.id}/input/input.txt", 'ans_file' => "/cj/problem/#{tc.id}/answer.txt" },
                   json['testcases'].fetch(tc.id.to_s))
    end
    assert_equal ['/cj/init/init.sh', '/cj/init/postgresql_config.yml', '/cj/work'], argv.values_at(0, 2, 3)
    assert lines.any? { |l| l.include?('init command in the sandbox = /cj/init/init.sh {"testcases":') }, lines.join("\n")
    assert lines.any? { |l| l.include?('init finished: exit 0') }, lines.join("\n")
  end

  test 'a PostgreSQL dataset whose sandbox cannot reach PostgreSQL: the grader error names the setting; nothing runs' do
    write_initializer("#!/bin/sh\necho ran\n")
    File.write(@ds_dir + 'initializers/postgresql_config.yml', "database_name: db\n")
    box = InitializerBoxOnHost.new
    without_postgres_reach do
      CafeJudge::Isolate.stub(:new, box) do
        raised = assert_raises(GraderError) { @judge.run_initializer(@dataset) }
        assert_equal CafeJudge::InitializerRun::POSTGRES_MESSAGE, raised.message
        assert_match(/sandbox_network: postgres: true/, raised.message)
        assert_equal 'The grader is not set up for database problems. Please tell the staff.', raised.message_for_user
      end
    end
    assert_empty box.calls
  end

  # a sandbox does not reach PostgreSQL and the grader does: the gate refuses
  def without_postgres_reach(&block)
    CafeJudge::SandboxNetwork.stub(:connect_from_box, :not_connected) do
      CafeJudge::SandboxNetwork.stub(:host_can_connect?, true, &block)
    end
  end

  test 'checker_sandbox: false: a PostgreSQL dataset is still checked, and the initializer does not run on the host' do
    @conf[:checker_sandbox] = false
    write_initializer("#!/bin/sh\ntouch \"$3/was-here\"\n")
    File.write(@ds_dir + 'initializers/postgresql_config.yml', "database_name: db\n")
    without_postgres_reach do
      assert_equal CafeJudge::InitializerRun::POSTGRES_MESSAGE, assert_raises(GraderError) { @judge.run_initializer(@dataset) }.message
    end
    assert_not (@ds_dir + 'init_workspace/was-here').exist?
  end

  test 'an initializer past its bound raises a GraderError for the submission (checker_sandbox: false, on the host)' do
    @conf[:limits] = { initializer_timeout: 1 }
    @conf[:checker_sandbox] = false
    write_initializer("#!/bin/sh\nsleep 30\n")
    error = assert_raises(GraderError) { @judge.run_initializer(@dataset) }
    assert_equal ['dataset initializer timed out after 1 s', @sub.id], [error.message, error.submission_id]
  end
end
