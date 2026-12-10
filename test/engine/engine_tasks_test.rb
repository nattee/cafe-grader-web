require 'test_helper'
require 'rake'

# engine:namecheck and engine:reset_datasets, run in-process.
class EngineTasksTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('engine:namecheck')
    @ds = submissions(:add1_by_admin).problem.live_dataset
    @saved_worker_id = Rails.configuration.worker[:worker_id]
    Rails.configuration.worker[:worker_id] = @worker_id = 41
    @env = ENV.to_h.slice('TYPE', 'CONFIRM')
  end

  teardown do
    Rails.configuration.worker[:worker_id] = @saved_worker_id
    %w[TYPE CONFIRM].each { |k| ENV.delete(k) }
    @env.each { |k, v| ENV[k] = v }
  end

  # [output, exit status]
  def run_task(name)
    status = 0
    out, = capture_io do
      Rake::Task[name].reenable
      Rake::Task[name].invoke
    rescue SystemExit => e
      status = e.status
    end
    [out, status]
  end

  test 'NameScan finds refused names by kind and reports problem ids only' do
    pid = @ds.problem_id
    assert_equal({ code: [], dataset: [], file: [] }, NameScan.call)
    @ds.testcases.first.update_columns(code_name: 'a:b')
    @ds.update_columns(name: 'x/y', main_filename: '-m.cpp')
    found = NameScan.call
    assert_equal [pid], found[:code]
    assert_equal [pid], found[:dataset]
    assert_equal [pid], found[:file]
    @ds.update_columns(name: 'a:b', main_filename: 'a:b.cpp')
    @ds.testcases.first.update_columns(code_name: 'lib')
    assert_equal({ code: [pid], dataset: [], file: [] }, NameScan.call)
  end

  test 'NameScan reads attachment names as the judge host writes them' do
    @ds.data_files.attach(io: StringIO.new(''), filename: '-d.txt')
    assert_equal [@ds.problem_id], NameScan.call[:file]
  end

  test 'engine:namecheck is silent about names and exits 0 on a clean database' do
    out, status = run_task('engine:namecheck')
    assert_equal 0, status
    assert_match(/0 problem\(s\) with a refused testcase code name/, out)
  end

  test 'engine:namecheck exits 1 and lists the problem id' do
    @ds.testcases.first.update_columns(code_name: 'source')
    out, status = run_task('engine:namecheck')
    assert_equal 1, status
    assert_includes out, "1 problem(s) with a refused testcase code name(s): #{@ds.problem_id}"
  end

  test 'engine:reset_datasets without CONFIRM changes nothing' do
    @ds.update_columns(evaluation_type: Dataset.evaluation_types[:postgres])
    WorkerDataset.create!(worker_id: @worker_id, dataset_id: @ds.id, testcases_status: :ready)
    ENV['TYPE'] = 'postgres'
    out, status = run_task('engine:reset_datasets')
    assert_equal 1, status
    assert_includes out, 'nothing changed'
    assert_includes out, 'holds every row twice'
    assert_equal 1, WorkerDataset.where(dataset_id: @ds.id).count
  end

  test 'engine:reset_datasets CONFIRM=1 deletes only this worker rows of PostgreSQL datasets' do
    other = Dataset.where.not(id: @ds.id).first || @ds.dup.tap { |d| d.update!(name: 'other_ds'); d.save! }
    @ds.update_columns(evaluation_type: Dataset.evaluation_types[:postgres])
    other.update_columns(evaluation_type: Dataset.evaluation_types[:default])
    mine = WorkerDataset.create!(worker_id: @worker_id, dataset_id: @ds.id)
    elsewhere = WorkerDataset.create!(worker_id: @worker_id + 1, dataset_id: @ds.id)
    not_pg = WorkerDataset.create!(worker_id: @worker_id, dataset_id: other.id)
    ENV['TYPE'] = 'postgres'
    ENV['CONFIRM'] = '1'
    out, status = run_task('engine:reset_datasets')
    assert_equal 0, status
    assert_includes out, 'reset 1 PostgreSQL dataset(s)'
    assert_includes out, 'holds every row twice'
    refute WorkerDataset.exists?(mine.id)
    assert WorkerDataset.exists?(elsewhere.id)
    assert WorkerDataset.exists?(not_pg.id)
  end
end
