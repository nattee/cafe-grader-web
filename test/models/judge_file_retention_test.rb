require 'test_helper'

class JudgeFileRetentionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  test 'replacing a checker keeps the old file for 24 hours' do
    ds = datasets(:ds_add); ds.checker.attach(io: StringIO.new('old'), filename: 'chk'); old = ds.checker.blob
    assert_enqueued_with(job: JudgeFilePurgeJob, args: [old.id]) do
      ds.checker.attach(io: StringIO.new('new'), filename: 'chk')
    end
    assert ActiveStorage::Blob.exists?(old.id)
    assert_equal 'old', old.download
    job = enqueued_jobs.select { |j| j[:job] == JudgeFilePurgeJob }.last
    assert_in_delta 24.hours.from_now.to_f, job[:at], 5
  end

  # ProblemImporter#read_cpp_extras replaces a file of the same name by
  # destroying its attachment and attaching the new file.
  test 'a manager, initializer or data file the importer replaces stays readable for 24 hours' do
    ds = datasets(:ds_add)
    %i[managers initializers data_files].each do |name|
      ds.public_send(name).attach(io: StringIO.new("old #{name}"), filename: 'same.h')
      old = ds.public_send(name).first.blob
      assert_enqueued_with(job: JudgeFilePurgeJob, args: [old.id]) do
        ds.public_send(name).each { |f| f.destroy if f.filename == 'same.h' }
        ds.reload
        ds.public_send(name).attach(io: StringIO.new("new #{name}"), filename: 'same.h')
      end
      assert_equal "old #{name}", ActiveStorage::Blob.find(old.id).download, name
      assert_equal "new #{name}", ds.reload.public_send(name).first.download, name
      job = enqueued_jobs.select { |j| j[:job] == JudgeFilePurgeJob && j[:args] == [old.id] }.last
      assert_in_delta 24.hours.from_now.to_f, job[:at], 5
    end
  end

  test 'deleting a testcase keeps its files for 24 hours' do
    tc = testcases(:tc_add_1)
    tc.inp_file.attach(io: StringIO.new('1 2'), filename: 'in.txt'); blob = tc.inp_file.blob
    assert_enqueued_with(job: JudgeFilePurgeJob, args: [blob.id]) { tc.destroy }
    assert ActiveStorage::Blob.exists?(blob.id)
  end

  test 'destroying a dataset keeps its checker for 24 hours' do
    ds = Dataset.create!(problem: problems(:prob_add), name: 'Tmp', time_limit: 1.0, memory_limit: 256,
                         score_type: 0, evaluation_type: 0)
    ds.checker.attach(io: StringIO.new('chk'), filename: 'chk'); blob = ds.checker.blob
    assert_enqueued_with(job: JudgeFilePurgeJob, args: [blob.id]) { ds.destroy }
    assert ActiveStorage::Blob.exists?(blob.id)
  end

  test 'a submission\'s compiled files are still purged at once' do
    sub = submissions(:add1_by_admin)
    sub.compiled_files.attach(io: StringIO.new('x'), filename: 'a.out')
    blob = sub.compiled_files.first.blob
    assert_no_enqueued_jobs(only: JudgeFilePurgeJob) { sub.compiled_files.purge }
    assert_not ActiveStorage::Blob.exists?(blob.id)
  end
end
