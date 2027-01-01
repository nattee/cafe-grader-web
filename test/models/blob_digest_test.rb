require 'test_helper'
require 'rake'

class BlobDigestTest < ActiveSupport::TestCase
  test 'sha256_for computes once and stores' do
    ds = datasets(:ds_add); ds.checker.attach(io: StringIO.new('abc'), filename: 'chk')
    assert_difference -> { BlobDigest.count }, 1 do
      2.times { assert_equal Digest::SHA256.hexdigest('abc'), BlobDigest.sha256_for(ds.checker.blob) }
    end
    assert_equal 3, BlobDigest.find_by(blob_id: ds.checker.blob.id).byte_size
  end

  test 'blob_for survives the purge of one of two blobs with the same content' do
    a = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('same'), filename: 'a')
    b = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('same'), filename: 'b')
    sha = BlobDigest.sha256_for(a); BlobDigest.sha256_for(b)
    a.purge
    assert_equal b, BlobDigest.blob_for(sha)
    b.purge
    assert_nil BlobDigest.blob_for(sha)
  end

  test('blob_for refuses a string that is not a hash') do
    assert_nil BlobDigest.blob_for('../etc/passwd')
    assert_nil BlobDigest.blob_for(nil)
    assert_nil BlobDigest.blob_for('A' * 64)
  end
end

class JudgeBackfillDigestsTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('judge:backfill_digests')
    Rake::Task['judge:backfill_digests'].reenable
  end

  def run_task
    Rake::Task['judge:backfill_digests'].reenable
    out, = capture_io { Rake::Task['judge:backfill_digests'].invoke }
    out
  end

  test 'digests attached files, a second run adds none, a missing file is counted and skipped' do
    ds = datasets(:ds_add)
    ds.checker.attach(io: StringIO.new('chk'), filename: 'chk')
    ds.data_files.attach(io: StringIO.new('gone'), filename: 'gone.txt')
    tc = testcases(:tc_add_1)
    tc.inp_file.attach(io: StringIO.new('1 2'), filename: 'in.txt')
    unrelated = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('zzz'), filename: 'z')
    BlobDigest.delete_all
    ActiveStorage::Blob.service.delete(ds.data_files.first.blob.key)

    out = nil
    assert_difference -> { BlobDigest.count }, 2 do
      assert_nothing_raised { out = run_task }
    end
    assert_match(/blobs with no file: 1/, out)
    assert BlobDigest.exists?(blob_id: ds.checker.blob.id)
    assert BlobDigest.exists?(blob_id: tc.inp_file.blob.id)
    assert_not BlobDigest.exists?(blob_id: unrelated.id)

    assert_no_difference -> { BlobDigest.count } do
      run_task
    end
  end

  test 'a file that fails some other way is counted and the run goes on' do
    ds = datasets(:ds_add)
    ds.checker.attach(io: StringIO.new('chk'), filename: 'chk')
    ds.data_files.attach(io: StringIO.new('data'), filename: 'data.txt')
    BlobDigest.delete_all
    bad = ds.checker.blob.id
    real = BlobDigest.method(:sha256_for)
    out = nil
    BlobDigest.stub(:sha256_for, ->(blob) { blob.id == bad ? raise(Errno::EACCES, 'storage') : real.call(blob) }) do
      out = run_task
    end
    assert_match(/blobs that failed: 1/, out)
    assert BlobDigest.exists?(blob_id: ds.data_files.first.blob.id), 'the other file is still digested'
  end
end
